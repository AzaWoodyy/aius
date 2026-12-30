// What only macOS can do: microphone, hotkey, speech engine, HTTPS, paste, overlay.
// Every decision lives in the Blood code, which polls mac_next() for events.
#import <AVFoundation/AVFoundation.h>
#import <Accelerate/Accelerate.h>
#import <AppKit/AppKit.h>
#import <ApplicationServices/ApplicationServices.h>
#import <AudioToolbox/AudioToolbox.h>
#import <Carbon/Carbon.h>
#import <CoreAudio/CoreAudio.h>
#import <IOKit/IOKitLib.h>
#import <QuartzCore/QuartzCore.h>
#include <fcntl.h>
#include <math.h>
#include <os/lock.h>
#include <signal.h>
#include <stdatomic.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>
#include "native.h"
#include "transcribe.h"

enum { MAX_SECONDS = 900, IDLE_MIC_SECONDS = 3, MAX_RATE = 192000, PCM_RATE = 16000 };
enum { RING_CAP = 262144, RING_MASK = RING_CAP - 1 };
enum { CHUNK_FLOATS = 262144, CHUNK_BYTES = CHUNK_FLOATS * (int)sizeof(float), MAX_CHUNKS = 58 };
static const uint64_t MAX_PCM16 = (uint64_t)PCM_RATE * MAX_SECONDS;
static const size_t SNAPSHOT_MAX_BYTES = 64 * 1024 * 1024;
static const off_t LOG_ROTATE_BYTES = 2 * 1024 * 1024;

static NSString *str(const uint8_t *p, size_t n) {
    return [[NSString alloc] initWithBytes:p length:n encoding:NSUTF8StringEncoding] ?: @"";
}

// ---- events: any thread posts, the main thread reads ----
static NSMutableArray<NSArray *> *queue;
void post(uint32_t kind, uint64_t ident) {
    @synchronized(queue) { [queue addObject:@[ @(kind), @(ident) ]]; }
    dispatch_async(dispatch_get_main_queue(), ^{
        [NSApp postEvent:[NSEvent otherEventWithType:NSEventTypeApplicationDefined location:NSZeroPoint modifierFlags:0
                                           timestamp:0 windowNumber:0 context:nil subtype:0 data1:0 data2:0] atStart:NO];
    });
}

uint64_t mac_date(void) { return (uint64_t)NSDate.date.timeIntervalSince1970; }
uint64_t mac_now(void) { return (uint64_t)(CACurrentMediaTime() * 1000); }

// ---- log and history, written off the main thread in files only the user can read ----
static dispatch_queue_t io_queue(void) {
    static dispatch_queue_t q;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        q = dispatch_queue_create("aius.io", dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0));
    });
    return q;
}
static int log_fd = -1;
static off_t log_size = 0;

static void ensure_dir(NSString *dir) {
    [NSFileManager.defaultManager createDirectoryAtPath:dir withIntermediateDirectories:YES
                                             attributes:@{NSFilePosixPermissions : @0700} error:nil];
}

static void write_all(int fd, const void *buf, size_t len) {
    const uint8_t *p = (const uint8_t *)buf;
    while (len > 0) {
        ssize_t n = write(fd, p, len);
        if (n <= 0) break;
        p += n;
        len -= (size_t)n;
    }
}

static NSString *log_file_path(void) {
    static NSString *p;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ p = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Logs/Aius/aius.log"]; });
    return p;
}

static void log_write_sync(NSData *d) {
    NSString *path = log_file_path();
    if (log_fd >= 0 && log_size >= LOG_ROTATE_BYTES) {
        close(log_fd);
        log_fd = -1;
        log_size = 0;
        NSString *bak = [path stringByAppendingString:@".1"];
        rename(path.fileSystemRepresentation, bak.fileSystemRepresentation);
    }
    if (log_fd < 0) {
        ensure_dir(path.stringByDeletingLastPathComponent);
        log_fd = open(path.fileSystemRepresentation, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0600);
        if (log_fd < 0) return;
        struct stat st;
        log_size = fstat(log_fd, &st) == 0 ? st.st_size : 0;
    }
    write_all(log_fd, d.bytes, d.length);
    log_size += (off_t)d.length;
}

static void io_flush(void) {
    dispatch_sync(io_queue(), ^{
        if (log_fd >= 0) { close(log_fd); log_fd = -1; }
    });
}

void note(NSString *line) {
    if (!line) return;
    struct timespec ts;
    clock_gettime(CLOCK_REALTIME, &ts);
    struct tm tm;
    localtime_r(&ts.tv_sec, &tm);
    char prefix[32];
    int pn = snprintf(prefix, sizeof(prefix), "%04d-%02d-%02d %02d:%02d:%02d.%03ld ",
                      tm.tm_year + 1900, tm.tm_mon + 1, tm.tm_mday, tm.tm_hour, tm.tm_min, tm.tm_sec, ts.tv_nsec / 1000000L);
    NSData *msg = [line dataUsingEncoding:NSUTF8StringEncoding];
    NSMutableData *buf = [NSMutableData dataWithCapacity:(size_t)pn + msg.length + 1];
    [buf appendBytes:prefix length:(size_t)pn];
    if (msg.length) [buf appendData:msg];
    const char nl = '\n';
    [buf appendBytes:&nl length:1];
    dispatch_async(io_queue(), ^{ log_write_sync(buf); });
}
void mac_log(const uint8_t *p, size_t n) { note(str(p, n)); }

NSString *data_path(NSString *name) { return [[NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support/Aius"] stringByAppendingPathComponent:name]; }
uint64_t mac_words_ver(void) {
    struct stat st;
    if (stat(data_path(@"mots.txt").fileSystemRepresentation, &st) != 0 || st.st_size <= 0) return 0;
    uint64_t h = ((uint64_t)st.st_mtimespec.tv_sec * 1000003ULL) ^ ((uint64_t)st.st_mtimespec.tv_nsec * 31ULL) ^ ((uint64_t)st.st_size << 32);
    return h ? h : 1;
}
// The user's own words, one per line, in a file they can edit.
size_t mac_words(uint8_t *out, size_t cap) {
    NSData *d = [NSData dataWithContentsOfFile:data_path(@"mots.txt")];
    if (d.length > cap) { note(@"mots.txt is too long"); return 0; }
    if (d.length) memcpy(out, d.bytes, d.length);
    return d.length;
}
static id<NSObject> app_activity;
void mac_active(bool on) {
    if (on && !app_activity) {
        app_activity = [NSProcessInfo.processInfo beginActivityWithOptions:NSActivityUserInitiatedAllowingIdleSystemSleep reason:@"Active dictation"];
    } else if (!on && app_activity) {
        [NSProcessInfo.processInfo endActivity:app_activity];
        app_activity = nil;
    }
}

static NSString *last_dictation;
static uint64_t last_dictation_ver;
static NSString *read_last_history_line(const char *path, off_t size) {
    int fd = open(path, O_RDONLY | O_CLOEXEC);
    if (fd < 0) return nil;
    size_t windows[2] = {4096, 65536};
    NSString *result = nil;
    for (int w = 0; w < 2 && !result; w++) {
        size_t len = (size_t)MIN((off_t)windows[w], size);
        if (len == 0) break;
        char *buf = malloc(len);
        if (!buf) break;
        off_t off = size - (off_t)len;
        ssize_t rd = pread(fd, buf, len, off);
        if (rd > 0) {
            const char *p = buf, *end = buf + rd;
            while (end > p && (end[-1] == '\n' || end[-1] == '\r')) end--;
            const char *start = end;
            while (start > p && start[-1] != '\n') start--;
            // Retry with the larger window if the last line was truncated at the start of the slice.
            if (start == p && off > 0 && w == 0) { free(buf); continue; }
            if (end > start) {
                NSDictionary *one = [NSJSONSerialization JSONObjectWithData:[NSData dataWithBytesNoCopy:(void *)start length:(NSUInteger)(end - start) freeWhenDone:NO] options:0 error:nil];
                if ([one isKindOfClass:NSDictionary.class] && [one[@"clean"] isKindOfClass:NSString.class]) {
                    result = [one[@"clean"] copy];
                }
            }
        }
        free(buf);
        break;
    }
    close(fd);
    return result;
}

static NSString *latest_dictation_text(void) {
    io_flush();
    NSString *path = data_path(@"history.jsonl");
    struct stat st;
    if (stat(path.fileSystemRepresentation, &st) != 0 || st.st_size <= 0) {
        last_dictation = nil;
        last_dictation_ver = 0;
        return nil;
    }
    uint64_t ver = ((uint64_t)st.st_mtimespec.tv_sec * 1000003ULL) ^ ((uint64_t)st.st_mtimespec.tv_nsec * 31ULL) ^ ((uint64_t)st.st_size << 32);
    if (!ver) ver = 1;
    if (last_dictation && ver == last_dictation_ver) return last_dictation;
    last_dictation = read_last_history_line(path.fileSystemRepresentation, st.st_size);
    last_dictation_ver = ver;
    return last_dictation;
}

void mac_history(const uint8_t *p, size_t n) {
    if (caret_last_secure()) {
        note(@"history skipped in secure field");
        return;
    }
    NSString *line = str(p, n);
    NSDictionary *one = [NSJSONSerialization JSONObjectWithData:[line dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil];
    if ([one isKindOfClass:NSDictionary.class] && [one[@"clean"] isKindOfClass:NSString.class]) {
        last_dictation = [one[@"clean"] copy];
        last_dictation_ver = 0;
    }
    NSData *payload = [[line stringByAppendingString:@"\n"] dataUsingEncoding:NSUTF8StringEncoding];
    NSString *path = data_path(@"history.jsonl");
    dispatch_async(io_queue(), ^{
        ensure_dir(path.stringByDeletingLastPathComponent);
        int fd = open(path.fileSystemRepresentation, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0600);
        if (fd < 0) return;
        write_all(fd, payload.bytes, payload.length);
        close(fd);
    });
}

// ---- microphone: prepared input-only HAL IOProc -> pre-faulted SPSC ring -> streaming 16 kHz vDSP resampler -> chunked mmap store ----
static float *ring_buf;
static _Atomic uint64_t ring_w, ring_r;
static _Atomic bool ring_capturing;
static _Atomic uint32_t active_channel;

static os_unfair_lock audio_lock = OS_UNFAIR_LOCK_INIT;
static float *pcm_chunks[MAX_CHUNKS];
static bool pcm_reusable[MAX_CHUNKS];
static uint64_t pcm_len;

// Incremental multi-band adaptive VAD (protected by audio_lock): 100 Hz HPF + 4 kHz fricative band + 1 s min-stat floor.
enum { VAD_FRAME = 320, VAD_MAX_FRAMES = 45000, VAD_FLOOR_WIN = 50 };
typedef struct { float b0, b1, b2, a1, a2, z1, z2; } Biquad;
static Biquad vad_hp1, vad_hp2, vad_fric;
static float vad_levels[VAD_MAX_FRAMES];
static float vad_raw[VAD_MAX_FRAMES];
static uint64_t vad_frames;
static float vad_floor_ring[VAD_FLOOR_WIN];
static uint64_t vad_floor_n;
static int vad_consec;

static Biquad make_hpf(float fs, float fc, float q) {
    float w0 = 2.0f * (float)M_PI * fc / fs, c = cosf(w0), s = sinf(w0), alpha = s / (2.0f * q), a0 = 1.0f + alpha;
    return (Biquad){(1.0f + c) / (2.0f * a0), -(1.0f + c) / a0, (1.0f + c) / (2.0f * a0), -2.0f * c / a0, (1.0f - alpha) / a0, 0, 0};
}
static inline float bq_step(Biquad *b, float x) {
    float y = b->b0 * x + b->z1;
    b->z1 = b->b1 * x - b->a1 * y + b->z2;
    b->z2 = b->b2 * x - b->a2 * y;
    return y;
}
static void vad_reset_locked(void) {
    vad_hp1 = make_hpf(PCM_RATE, 100.0f, 0.70710678f);
    vad_hp2 = make_hpf(PCM_RATE, 100.0f, 0.70710678f);
    vad_fric = make_hpf(PCM_RATE, 4000.0f, 0.70710678f);
    vad_frames = 0;
    vad_floor_n = 0;
    vad_consec = 0;
}

// Streaming resampler state (protected by audio_lock).
enum { FIR_TAPS = 277, FIR_HALF = 138, RS_BUF_CAP = FIR_TAPS + 8192 };
static double in_rate = 48000.0;
static int rs_ratio = 3; // >0: integer vDSP_desamp, 0: direct 16k, -1: AudioConverterRef
static float rs_fir[FIR_TAPS];
static double rs_fir_rate = 0.0;
static float rs_hist[RS_BUF_CAP];
static size_t rs_hist_n = 0;
static AudioConverterRef rs_conv = NULL;
static double rs_conv_rate = 0.0;
static float rs_tmp[4096];

static AudioDeviceID hal_dev = kAudioObjectUnknown;
static AudioDeviceIOProcID hal_proc = NULL;
static bool hal_running = false;
static bool hal_listeners = false;
static AudioStreamBasicDescription hal_fmt;
static uint64_t mic_use;
static bool mic_active;
static bool active_mic_is_bt;
static AudioObjectPropertyListenerBlock dev_alive_blk, dev_rate_blk;
static dispatch_source_t mem_pressure_src;

static double bessel_i0(double x) {
    double sum = 1.0, term = 1.0;
    for (int k = 1; k < 32; k++) {
        term *= (x / (2.0 * k)) * (x / (2.0 * k));
        sum += term;
        if (term < 1e-16 * sum) break;
    }
    return sum;
}

static void build_kaiser_fir(double rate_hz) {
    if (fabs(rs_fir_rate - rate_hz) < 0.5) return;
    double fc = 7500.0 / rate_hz;
    if (fc >= 0.49) fc = 0.49;
    double beta = 8.96, i0b = bessel_i0(beta), sum = 0.0;
    for (int n = 0; n < FIR_TAPS; n++) {
        int k = n - FIR_HALF;
        double sinc = k == 0 ? 2.0 * fc : sin(2.0 * M_PI * fc * k) / (M_PI * k);
        double r = (double)(n - FIR_HALF) / (double)FIR_HALF;
        double w = bessel_i0(beta * sqrt(fmax(0.0, 1.0 - r * r))) / i0b;
        rs_fir[n] = (float)(sinc * w);
        sum += rs_fir[n];
    }
    for (int n = 0; n < FIR_TAPS; n++) rs_fir[n] = (float)(rs_fir[n] / sum);
    rs_fir_rate = rate_hz;
}

static void resampler_reset_locked(double rate_hz) {
    in_rate = rate_hz;
    rs_hist_n = 0;
    vad_reset_locked();
    if (fabs(rate_hz - 16000.0) < 1.0) {
        rs_ratio = 0;
        return;
    }
    int r = (int)llround(rate_hz / 16000.0);
    if (r >= 2 && r <= 12 && fabs(rate_hz - (double)r * 16000.0) < 1.0) {
        rs_ratio = r;
        build_kaiser_fir(rate_hz);
        memset(rs_hist, 0, FIR_HALF * sizeof(float));
        rs_hist_n = FIR_HALF;
        return;
    }
    rs_ratio = -1;
    if (rs_conv && fabs(rs_conv_rate - rate_hz) >= 0.5) {
        AudioConverterDispose(rs_conv);
        rs_conv = NULL;
        rs_conv_rate = 0.0;
    }
    if (!rs_conv) {
        AudioStreamBasicDescription src = {
            .mSampleRate = rate_hz, .mFormatID = kAudioFormatLinearPCM,
            .mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            .mBytesPerPacket = 4, .mFramesPerPacket = 1, .mBytesPerFrame = 4,
            .mChannelsPerFrame = 1, .mBitsPerChannel = 32
        };
        AudioStreamBasicDescription dst = src;
        dst.mSampleRate = 16000.0;
        if (AudioConverterNew(&src, &dst, &rs_conv) == noErr && rs_conv) {
            UInt32 prime = kConverterPrimeMethod_None;
            AudioConverterSetProperty(rs_conv, kAudioConverterPrimeMethod, sizeof(prime), &prime);
            rs_conv_rate = rate_hz;
        }
    } else {
        AudioConverterReset(rs_conv);
    }
}

static void pcm_append_locked(const float *src, size_t n) {
    while (n > 0 && pcm_len < MAX_PCM16) {
        size_t ci = (size_t)(pcm_len / CHUNK_FLOATS);
        size_t off = (size_t)(pcm_len % CHUNK_FLOATS);
        if (ci >= MAX_CHUNKS) break;
        if (!pcm_chunks[ci]) {
            void *p = mmap(NULL, CHUNK_BYTES, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
            if (p == MAP_FAILED) break;
            pcm_chunks[ci] = (float *)p;
            pcm_reusable[ci] = false;
        } else if (pcm_reusable[ci]) {
            madvise(pcm_chunks[ci], CHUNK_BYTES, MADV_FREE_REUSE);
            pcm_reusable[ci] = false;
        }
        size_t room = (size_t)MIN((uint64_t)(CHUNK_FLOATS - off), MAX_PCM16 - pcm_len);
        size_t k = MIN(n, room);
        memcpy(pcm_chunks[ci] + off, src, k * sizeof(float));
        pcm_len += k;
        src += k;
        n -= k;
    }
}

static void pcm_reclaim_locked(void) {
    pcm_len = 0;
    for (int i = 0; i < MAX_CHUNKS; i++) {
        if (pcm_chunks[i] && !pcm_reusable[i]) {
            madvise(pcm_chunks[i], CHUNK_BYTES, MADV_FREE_REUSABLE);
            pcm_reusable[i] = true;
        }
    }
}

enum { CONV_NEED_MORE = 0x4D4F5245 };
typedef struct { const float *ptr; UInt32 rem; } ConvFeed;
static OSStatus conv_input_cb(AudioConverterRef c, UInt32 *ioPackets, AudioBufferList *ioData, AudioStreamPacketDescription **outDesc, void *u) {
    (void)c; (void)outDesc;
    ConvFeed *f = (ConvFeed *)u;
    if (f->rem == 0) { *ioPackets = 0; return CONV_NEED_MORE; }
    UInt32 take = MIN(*ioPackets, f->rem);
    ioData->mNumberBuffers = 1;
    ioData->mBuffers[0].mNumberChannels = 1;
    ioData->mBuffers[0].mData = (void *)f->ptr;
    ioData->mBuffers[0].mDataByteSize = take * sizeof(float);
    f->ptr += take;
    f->rem -= take;
    *ioPackets = take;
    return noErr;
}

static void feed_resampler_locked(const float *in, size_t n) {
    if (n == 0) return;
    if (rs_ratio == 0) {
        pcm_append_locked(in, n);
        return;
    }
    if (rs_ratio > 0) {
        while (n > 0) {
            size_t room = RS_BUF_CAP - rs_hist_n;
            size_t k = MIN(n, room);
            memcpy(rs_hist + rs_hist_n, in, k * sizeof(float));
            rs_hist_n += k;
            in += k;
            n -= k;
            if (rs_hist_n >= FIR_TAPS) {
                size_t n_out = (rs_hist_n - FIR_TAPS) / (size_t)rs_ratio + 1;
                size_t done = 0;
                while (done < n_out) {
                    size_t batch = MIN(n_out - done, (size_t)4096);
                    vDSP_desamp(rs_hist + done * (size_t)rs_ratio, rs_ratio, rs_fir, rs_tmp, (vDSP_Length)batch, FIR_TAPS);
                    pcm_append_locked(rs_tmp, batch);
                    done += batch;
                }
                size_t consumed = n_out * (size_t)rs_ratio;
                rs_hist_n -= consumed;
                if (rs_hist_n > 0) memmove(rs_hist, rs_hist + consumed, rs_hist_n * sizeof(float));
            }
        }
        return;
    }
    if (!rs_conv) return;
    ConvFeed feed = {in, (UInt32)n};
    for (;;) {
        UInt32 out_frames = 4096;
        AudioBufferList abl = {.mNumberBuffers = 1, .mBuffers = {{.mNumberChannels = 1, .mDataByteSize = sizeof(rs_tmp), .mData = rs_tmp}}};
        OSStatus st = AudioConverterFillComplexBuffer(rs_conv, conv_input_cb, &feed, &out_frames, &abl, NULL);
        if (out_frames > 0) pcm_append_locked(rs_tmp, out_frames);
        if (st == CONV_NEED_MORE || st != noErr || out_frames == 0) break;
    }
}

static void drain_audio_locked(void) {
    uint64_t w = atomic_load_explicit(&ring_w, memory_order_acquire);
    uint64_t r = atomic_load_explicit(&ring_r, memory_order_relaxed);
    if (w <= r) return;
    if (w - r > RING_CAP) r = w - RING_CAP;
    float tmp[4096];
    while (r < w) {
        size_t avail = (size_t)MIN((uint64_t)4096, w - r);
        size_t idx = (size_t)(r & RING_MASK);
        size_t first = MIN(avail, (size_t)(RING_CAP - idx));
        memcpy(tmp, ring_buf + idx, first * sizeof(float));
        if (avail > first) memcpy(tmp + first, ring_buf, (avail - first) * sizeof(float));
        r += avail;
        atomic_store_explicit(&ring_r, r, memory_order_release);
        feed_resampler_locked(tmp, avail);
    }
}

static void drain_audio(void) {
    os_unfair_lock_lock(&audio_lock);
    drain_audio_locked();
    os_unfair_lock_unlock(&audio_lock);
}

static size_t pcm_copy_range_locked(uint64_t from, uint64_t to, float *dst) {
    if (to > pcm_len) to = pcm_len;
    if (to <= from) return 0;
    size_t copied = 0;
    while (from < to) {
        size_t ci = (size_t)(from / CHUNK_FLOATS);
        size_t off = (size_t)(from % CHUNK_FLOATS);
        if (ci >= MAX_CHUNKS || !pcm_chunks[ci]) break;
        size_t k = (size_t)MIN(to - from, (uint64_t)(CHUNK_FLOATS - off));
        memcpy(dst + copied, pcm_chunks[ci] + off, k * sizeof(float));
        copied += k;
        from += k;
    }
    return copied;
}

static void vad_advance_locked(void) {
    float raw[VAD_FRAME], hp[VAD_FRAME], fr[VAD_FRAME];
    while (vad_frames < VAD_MAX_FRAMES && (vad_frames + 1) * VAD_FRAME <= pcm_len) {
        if (pcm_copy_range_locked(vad_frames * VAD_FRAME, (vad_frames + 1) * VAD_FRAME, raw) < VAD_FRAME) break;
        for (int i = 0; i < VAD_FRAME; i++) {
            hp[i] = bq_step(&vad_hp2, bq_step(&vad_hp1, raw[i]));
            fr[i] = bq_step(&vad_fric, raw[i]);
        }
        float e_hp = 0, e_fr = 0;
        vDSP_rmsqv(hp, 1, &e_hp, VAD_FRAME);
        vDSP_rmsqv(fr, 1, &e_fr, VAD_FRAME);
        float e = fmaxf(e_hp, e_fr);
        vad_raw[vad_frames] = e;
        float floor_min = 0.0012f;
        if (vad_floor_n > 0) {
            uint64_t m = vad_floor_n < VAD_FLOOR_WIN ? vad_floor_n : VAD_FLOOR_WIN;
            floor_min = vad_floor_ring[0];
            for (uint64_t k = 1; k < m; k++) if (vad_floor_ring[k] < floor_min) floor_min = vad_floor_ring[k];
        }
        vad_floor_ring[vad_floor_n % VAD_FLOOR_WIN] = e;
        vad_floor_n++;
        float eff_floor = fminf(floor_min, 0.0025f);
        float thresh = fmaxf(0.0015f, eff_floor * 2.5f);
        float level = 0.0f;
        if (e > thresh) {
            vad_consec++;
            if (e >= 0.003f) {
                // Debounce isolated 20 ms desk/keyboard clicks; pass normal speech from frame 2 on.
                level = vad_consec >= 2 ? e : fminf(e, 0.002f);
            } else {
                // Require 100 ms (5 frames) of sustained quiet speech before lifting above cut.SILENCE (0.003).
                level = vad_consec >= 5 ? 0.0045f : e;
            }
        } else {
            vad_consec = 0;
            level = fminf(fmaxf(0.0f, e - eff_floor), 0.002f);
        }
        vad_levels[vad_frames++] = level;
    }
}

static bool lid_closed(void) {
    io_service_t root = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"));
    if (!root) return false;
    CFTypeRef val = IORegistryEntryCreateCFProperty(root, CFSTR("AppleClamshellState"), kCFAllocatorDefault, 0);
    IOObjectRelease(root);
    bool closed = val && CFGetTypeID(val) == CFBooleanGetTypeID() && CFBooleanGetValue((CFBooleanRef)val);
    if (val) CFRelease(val);
    return closed;
}

static UInt32 device_transport(AudioDeviceID dev) {
    if (dev == kAudioObjectUnknown) return 0;
    UInt32 t = 0, sz = sizeof(t);
    AudioObjectPropertyAddress addr = {kAudioDevicePropertyTransportType, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
    return AudioObjectGetPropertyData(dev, &addr, 0, NULL, &sz, &t) == noErr ? t : 0;
}

static bool is_bt_transport(UInt32 t) {
    return t == kAudioDeviceTransportTypeBluetooth || t == kAudioDeviceTransportTypeBluetoothLE;
}

static AudioDeviceID default_input_device(void) {
    AudioDeviceID dev = kAudioObjectUnknown;
    UInt32 sz = sizeof(dev);
    AudioObjectPropertyAddress addr = {kAudioHardwarePropertyDefaultInputDevice, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
    return AudioObjectGetPropertyData(kAudioObjectSystemObject, &addr, 0, NULL, &sz, &dev) == noErr ? dev : kAudioObjectUnknown;
}

static bool device_has_input(AudioDeviceID dev) {
    UInt32 alive = 0, sz = sizeof(alive);
    AudioObjectPropertyAddress alive_addr = {kAudioDevicePropertyDeviceIsAlive, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
    if (AudioObjectGetPropertyData(dev, &alive_addr, 0, NULL, &sz, &alive) != noErr || !alive) return false;
    AudioObjectPropertyAddress cfg_addr = {kAudioDevicePropertyStreamConfiguration, kAudioDevicePropertyScopeInput, kAudioObjectPropertyElementMain};
    sz = 0;
    if (AudioObjectGetPropertyDataSize(dev, &cfg_addr, 0, NULL, &sz) != noErr || sz < sizeof(AudioBufferList)) return false;
    AudioBufferList *list = malloc(sz);
    if (!list) return false;
    bool has = false;
    if (AudioObjectGetPropertyData(dev, &cfg_addr, 0, NULL, &sz, list) == noErr) {
        for (UInt32 i = 0; i < list->mNumberBuffers; i++) if (list->mBuffers[i].mNumberChannels > 0) { has = true; break; }
    }
    free(list);
    return has;
}

static NSString *const MIC_PREF = @"micro";

static NSString *device_string_prop(AudioDeviceID dev, AudioObjectPropertySelector sel) {
    CFStringRef s = NULL;
    UInt32 sz = sizeof(s);
    AudioObjectPropertyAddress addr = {sel, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
    if (AudioObjectGetPropertyData(dev, &addr, 0, NULL, &sz, &s) != noErr || !s) return nil;
    NSString *out = CFBridgingRelease(s);
    return out.length ? out : nil;
}

NSArray<NSDictionary<NSString *, NSString *> *> *audio_inputs(void) {
    NSMutableArray<NSDictionary<NSString *, NSString *> *> *out = [NSMutableArray new];
    AudioObjectPropertyAddress addr = {kAudioHardwarePropertyDevices, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
    UInt32 sz = 0;
    if (AudioObjectGetPropertyDataSize(kAudioObjectSystemObject, &addr, 0, NULL, &sz) != noErr || sz == 0) return out;
    UInt32 count = sz / sizeof(AudioDeviceID);
    AudioDeviceID *devs = malloc(sz);
    if (!devs) return out;
    if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &addr, 0, NULL, &sz, devs) == noErr) {
        for (UInt32 i = 0; i < count; i++) {
            if (!device_has_input(devs[i])) continue;
            NSString *uid = device_string_prop(devs[i], kAudioDevicePropertyDeviceUID);
            NSString *name = device_string_prop(devs[i], kAudioObjectPropertyName);
            if (!uid.length || !name.length) continue;
            bool bt = is_bt_transport(device_transport(devs[i]));
            [out addObject:@{@"uid" : uid, @"name" : name, @"bt" : bt ? @"1" : @"0"}];
        }
    }
    free(devs);
    return out;
}

NSString *audio_preferred_uid(void) {
    NSString *uid = [NSUserDefaults.standardUserDefaults stringForKey:MIC_PREF];
    return uid.length ? uid : @"";
}

static void mic_destroy(void);
static void mic_prewarm_if_ready(void);

void audio_set_preferred_uid(NSString *uid) {
    if (uid.length) [NSUserDefaults.standardUserDefaults setObject:uid forKey:MIC_PREF];
    else [NSUserDefaults.standardUserDefaults removeObjectForKey:MIC_PREF];
    if (!mic_active) {
        mic_destroy();
        mic_prewarm_if_ready();
    }
}

static AudioDeviceID find_input_by_uid(NSString *target) {
    if (!target.length) return kAudioObjectUnknown;
    AudioObjectPropertyAddress addr = {kAudioHardwarePropertyDevices, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
    UInt32 sz = 0;
    if (AudioObjectGetPropertyDataSize(kAudioObjectSystemObject, &addr, 0, NULL, &sz) != noErr || sz == 0) return kAudioObjectUnknown;
    UInt32 count = sz / sizeof(AudioDeviceID);
    AudioDeviceID *devs = malloc(sz);
    if (!devs) return kAudioObjectUnknown;
    AudioDeviceID found = kAudioObjectUnknown;
    if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &addr, 0, NULL, &sz, devs) == noErr) {
        for (UInt32 i = 0; i < count; i++) {
            if (!device_has_input(devs[i])) continue;
            if ([device_string_prop(devs[i], kAudioDevicePropertyDeviceUID) isEqualToString:target]) {
                found = devs[i];
                break;
            }
        }
    }
    free(devs);
    return found;
}

static AudioDeviceID find_builtin_input(void) {
    AudioObjectPropertyAddress addr = {kAudioHardwarePropertyDevices, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
    UInt32 sz = 0;
    if (AudioObjectGetPropertyDataSize(kAudioObjectSystemObject, &addr, 0, NULL, &sz) != noErr || sz == 0) return kAudioObjectUnknown;
    UInt32 count = sz / sizeof(AudioDeviceID);
    AudioDeviceID *devs = malloc(sz);
    if (!devs) return kAudioObjectUnknown;
    AudioDeviceID found = kAudioObjectUnknown;
    if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &addr, 0, NULL, &sz, devs) == noErr) {
        for (UInt32 i = 0; i < count; i++) {
            if (device_transport(devs[i]) == kAudioDeviceTransportTypeBuiltIn && device_has_input(devs[i])) {
                found = devs[i];
                break;
            }
        }
    }
    free(devs);
    return found;
}

static void mic_remove_listeners(void) {
    if (!hal_listeners || hal_dev == kAudioObjectUnknown) return;
    AudioObjectPropertyAddress alive_addr = {kAudioDevicePropertyDeviceIsAlive, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
    AudioObjectPropertyAddress rate_addr = {kAudioDevicePropertyNominalSampleRate, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
    if (dev_alive_blk) AudioObjectRemovePropertyListenerBlock(hal_dev, &alive_addr, dispatch_get_main_queue(), dev_alive_blk);
    if (dev_rate_blk) AudioObjectRemovePropertyListenerBlock(hal_dev, &rate_addr, dispatch_get_main_queue(), dev_rate_blk);
    dev_alive_blk = nil;
    dev_rate_blk = nil;
    hal_listeners = false;
}

static void mic_stop_hw(void) {
    atomic_store_explicit(&ring_capturing, false, memory_order_release);
    if (hal_running && hal_dev != kAudioObjectUnknown && hal_proc) {
        AudioDeviceStop(hal_dev, hal_proc);
    }
    hal_running = false;
}

static void mic_destroy(void) {
    mic_stop_hw();
    mic_remove_listeners();
    if (hal_proc && hal_dev != kAudioObjectUnknown) {
        AudioDeviceDestroyIOProcID(hal_dev, hal_proc);
    }
    hal_proc = NULL;
    hal_dev = kAudioObjectUnknown;
    active_mic_is_bt = false;
}

static void mic_close(void) {
    mic_destroy();
    os_unfair_lock_lock(&audio_lock);
    pcm_reclaim_locked();
    os_unfair_lock_unlock(&audio_lock);
}

static inline void ring_push_rt(const float *src, UInt32 n) {
    uint64_t w = atomic_load_explicit(&ring_w, memory_order_relaxed);
    uint64_t r = atomic_load_explicit(&ring_r, memory_order_acquire);
    uint64_t free_space = w >= r && (w - r) < RING_CAP ? RING_CAP - (w - r) : 0;
    if (n > free_space) n = (UInt32)free_space;
    if (n == 0) return;
    size_t idx = (size_t)(w & RING_MASK);
    size_t first = MIN((size_t)n, (size_t)(RING_CAP - idx));
    memcpy(ring_buf + idx, src, first * sizeof(float));
    if (n > first) memcpy(ring_buf, src + first, (n - first) * sizeof(float));
    atomic_store_explicit(&ring_w, w + n, memory_order_release);
}

static inline void ring_push_strided_rt(const float *src, UInt32 n, UInt32 ch, UInt32 cur) {
    uint64_t w = atomic_load_explicit(&ring_w, memory_order_relaxed);
    uint64_t r = atomic_load_explicit(&ring_r, memory_order_acquire);
    uint64_t free_space = w >= r && (w - r) < RING_CAP ? RING_CAP - (w - r) : 0;
    if (n > free_space) n = (UInt32)free_space;
    if (n == 0) return;
    for (UInt32 i = 0; i < n; i++) ring_buf[(w + i) & RING_MASK] = src[i * ch + cur];
    atomic_store_explicit(&ring_w, w + n, memory_order_release);
}

static bool hal_device_format(AudioDeviceID dev, AudioStreamBasicDescription *out) {
    UInt32 sz = sizeof(*out);
    AudioObjectPropertyAddress addr = {kAudioDevicePropertyStreamFormat, kAudioDevicePropertyScopeInput, kAudioObjectPropertyElementMain};
    if (AudioObjectGetPropertyData(dev, &addr, 0, NULL, &sz, out) == noErr && out->mSampleRate >= 8000 && out->mSampleRate <= MAX_RATE) return true;
    Float64 sr = 0;
    sz = sizeof(sr);
    AudioObjectPropertyAddress sr_addr = {kAudioDevicePropertyNominalSampleRate, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
    if (AudioObjectGetPropertyData(dev, &sr_addr, 0, NULL, &sz, &sr) != noErr || sr < 8000 || sr > MAX_RATE) return false;
    memset(out, 0, sizeof(*out));
    out->mSampleRate = sr;
    out->mFormatID = kAudioFormatLinearPCM;
    out->mFormatFlags = kAudioFormatFlagIsFloat;
    out->mBitsPerChannel = 32;
    out->mChannelsPerFrame = 1;
    out->mBytesPerFrame = 4;
    return true;
}

static AudioDeviceID pick_input_device(void) {
    AudioDeviceID def = default_input_device();
    AudioDeviceID wanted = find_input_by_uid(audio_preferred_uid());
    if (wanted == kAudioObjectUnknown && !lid_closed() && is_bt_transport(device_transport(def))) {
        wanted = find_builtin_input();
    }
    if (wanted != kAudioObjectUnknown && device_has_input(wanted)) return wanted;
    return device_has_input(def) ? def : kAudioObjectUnknown;
}

static bool mic_prepare(AudioDeviceID dev) {
    if (dev == kAudioObjectUnknown || !device_has_input(dev)) return false;
    if (hal_proc && hal_dev == dev) return true;
    mic_destroy();
    AudioStreamBasicDescription fmt;
    if (!hal_device_format(dev, &fmt)) return false;
    hal_fmt = fmt;
    atomic_store_explicit(&active_channel, 0, memory_order_relaxed);
    bool is_float = (fmt.mFormatFlags & kAudioFormatFlagIsFloat) != 0;
    bool is_s16 = !is_float && (fmt.mFormatFlags & kAudioFormatFlagIsSignedInteger) && fmt.mBitsPerChannel == 16;
    bool is_s32 = !is_float && (fmt.mFormatFlags & kAudioFormatFlagIsSignedInteger) && fmt.mBitsPerChannel == 32;
    if (!is_float && !is_s16 && !is_s32) return false;

    OSStatus os = AudioDeviceCreateIOProcIDWithBlock(&hal_proc, dev, NULL, ^(const AudioTimeStamp *nowTS, const AudioBufferList *inData, const AudioTimeStamp *inTime, AudioBufferList *outData, const AudioTimeStamp *outTime) {
        (void)nowTS; (void)inTime; (void)outData; (void)outTime;
        if (!atomic_load_explicit(&ring_capturing, memory_order_acquire) || !inData || inData->mNumberBuffers == 0) return;
        if (is_float) {
            if (inData->mNumberBuffers == 1) {
                UInt32 ch = inData->mBuffers[0].mNumberChannels;
                if (ch == 0 || !inData->mBuffers[0].mData) return;
                UInt32 n = inData->mBuffers[0].mDataByteSize / (ch * (UInt32)sizeof(float));
                if (n == 0) return;
                const float *src = (const float *)inData->mBuffers[0].mData;
                if (ch == 1) {
                    ring_push_rt(src, n);
                } else {
                    UInt32 cur = atomic_load_explicit(&active_channel, memory_order_relaxed);
                    if (cur >= ch) cur = 0;
                    float cur_e = 0, best_e = -1.0f;
                    UInt32 best = cur;
                    for (UInt32 c = 0; c < ch; c++) {
                        float e = 0;
                        for (UInt32 i = 0; i < n; i++) { float v = src[i * ch + c]; e += v * v; }
                        if (c == cur) cur_e = e;
                        if (e > best_e) { best_e = e; best = c; }
                    }
                    if (best != cur && best_e > 1e-6f && best_e > cur_e * 2.0f) {
                        cur = best;
                        atomic_store_explicit(&active_channel, cur, memory_order_relaxed);
                    }
                    ring_push_strided_rt(src, n, ch, cur);
                }
            } else {
                UInt32 nb = inData->mNumberBuffers;
                UInt32 cur = atomic_load_explicit(&active_channel, memory_order_relaxed);
                if (cur >= nb) cur = 0;
                float cur_e = -1.0f, best_e = -1.0f;
                UInt32 best = cur;
                for (UInt32 b = 0; b < nb; b++) {
                    const float *src = (const float *)inData->mBuffers[b].mData;
                    UInt32 ch = inData->mBuffers[b].mNumberChannels;
                    if (!src || ch == 0) continue;
                    UInt32 n = inData->mBuffers[b].mDataByteSize / (ch * (UInt32)sizeof(float));
                    if (n == 0) continue;
                    float e = 0;
                    for (UInt32 i = 0; i < n; i++) { float v = src[i * ch]; e += v * v; }
                    if (b == cur) cur_e = e;
                    if (e > best_e) { best_e = e; best = b; }
                }
                if (best != cur && (cur_e < 0.0f || (best_e > 1e-6f && best_e > cur_e * 2.0f))) {
                    cur = best;
                    atomic_store_explicit(&active_channel, cur, memory_order_relaxed);
                }
                const float *chosen = (const float *)inData->mBuffers[cur].mData;
                UInt32 ch = inData->mBuffers[cur].mNumberChannels;
                if (chosen && ch > 0) {
                    UInt32 n = inData->mBuffers[cur].mDataByteSize / (ch * (UInt32)sizeof(float));
                    if (n > 0) {
                        if (ch == 1) ring_push_rt(chosen, n);
                        else ring_push_strided_rt(chosen, n, ch, 0);
                    }
                }
            }
        } else {
            // Signed 16-bit or 32-bit integer PCM fallback (rare BT/USB headsets).
            UInt32 ch = inData->mBuffers[0].mNumberChannels;
            if (ch == 0 || !inData->mBuffers[0].mData) return;
            UInt32 bps = is_s16 ? 2 : 4;
            UInt32 n = inData->mBuffers[0].mDataByteSize / (ch * bps);
            uint64_t w = atomic_load_explicit(&ring_w, memory_order_relaxed);
            uint64_t r = atomic_load_explicit(&ring_r, memory_order_acquire);
            uint64_t free_space = w >= r && (w - r) < RING_CAP ? RING_CAP - (w - r) : 0;
            if (n > free_space) n = (UInt32)free_space;
            if (n == 0) return;
            if (is_s16) {
                const int16_t *s = (const int16_t *)inData->mBuffers[0].mData;
                for (UInt32 i = 0; i < n; i++) ring_buf[(w + i) & RING_MASK] = (float)s[i * ch] / 32768.0f;
            } else {
                const int32_t *s = (const int32_t *)inData->mBuffers[0].mData;
                for (UInt32 i = 0; i < n; i++) ring_buf[(w + i) & RING_MASK] = (float)s[i * ch] / 2147483648.0f;
            }
            atomic_store_explicit(&ring_w, w + n, memory_order_release);
        }
    });
    if (os != noErr || !hal_proc) { hal_proc = NULL; return false; }

    hal_dev = dev;
    active_mic_is_bt = is_bt_transport(device_transport(dev));
    AudioDeviceID watched = dev;
    AudioObjectPropertyAddress alive_addr = {kAudioDevicePropertyDeviceIsAlive, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
    AudioObjectPropertyAddress rate_addr = {kAudioDevicePropertyNominalSampleRate, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
    dev_alive_blk = ^(UInt32 n, const AudioObjectPropertyAddress *a) {
        (void)n; (void)a;
        if (watched != hal_dev) return;
        if (!device_has_input(watched)) {
            bool was_active = mic_active;
            mic_destroy();
            if (was_active) {
                note(@"audio device disconnected mid-dictation, finishing captured audio");
                post(EV_FINISH, 0);
            }
        }
    };
    dev_rate_blk = ^(UInt32 n, const AudioObjectPropertyAddress *a) {
        (void)n; (void)a;
        if (watched != hal_dev) return;
        AudioStreamBasicDescription nf;
        if (!hal_device_format(watched, &nf) || fabs(nf.mSampleRate - hal_fmt.mSampleRate) > 1.0) {
            bool was_active = mic_active;
            mic_destroy();
            if (was_active) {
                note(@"audio sample rate changed mid-dictation, finishing captured audio");
                post(EV_FINISH, 0);
            }
        }
    };
    AudioObjectAddPropertyListenerBlock(dev, &alive_addr, dispatch_get_main_queue(), dev_alive_blk);
    AudioObjectAddPropertyListenerBlock(dev, &rate_addr, dispatch_get_main_queue(), dev_rate_blk);
    hal_listeners = true;
    return true;
}

static bool mic_auth_ok, ui_running;
static void mic_prewarm_if_ready(void) {
    if (!ui_running || mic_active || hal_proc) return;
    if (!mic_auth_ok) {
        mic_auth_ok = [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeAudio] == AVAuthorizationStatusAuthorized;
        if (!mic_auth_ok) return;
    }
    AudioDeviceID dev = pick_input_device();
    if (dev == kAudioObjectUnknown || is_bt_transport(device_transport(dev))) return;
    mic_prepare(dev);
}
bool mac_audio_start(void) {
    if (!mic_auth_ok) {
        mic_auth_ok = [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeAudio] == AVAuthorizationStatusAuthorized;
        if (!mic_auth_ok) return false;
    }
    AudioDeviceID wanted = pick_input_device();
    if (wanted == kAudioObjectUnknown) return false;
    if (!hal_proc || hal_dev != wanted) {
        if (!mic_prepare(wanted)) return false;
    }
    atomic_store_explicit(&ring_capturing, false, memory_order_release);
    os_unfair_lock_lock(&audio_lock);
    uint64_t w = atomic_load_explicit(&ring_w, memory_order_acquire);
    atomic_store_explicit(&ring_r, w, memory_order_release);
    pcm_len = 0;
    resampler_reset_locked(hal_fmt.mSampleRate);
    os_unfair_lock_unlock(&audio_lock);
    atomic_store_explicit(&ring_capturing, true, memory_order_release);
    if (!hal_running) {
        if (AudioDeviceStart(hal_dev, hal_proc) != noErr) {
            atomic_store_explicit(&ring_capturing, false, memory_order_release);
            mic_destroy();
            return false;
        }
        hal_running = true;
    }
    mic_active = true;
    return true;
}
void mac_audio_stop(void) {
    mic_active = false;
    atomic_store_explicit(&ring_capturing, false, memory_order_release);
    uint64_t mine = ++mic_use;
    if (active_mic_is_bt) {
        mic_close();
        return;
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, IDLE_MIC_SECONDS * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        if (mine == mic_use && !mic_active) {
            // Stop hardware (orange mic dot turns off) while keeping IOProc prepared for fast next start; reclaim audio RAM.
            mic_stop_hw();
            os_unfair_lock_lock(&audio_lock);
            pcm_reclaim_locked();
            os_unfair_lock_unlock(&audio_lock);
        }
    });
}
void mac_audio_hold(void) { mic_use++; }
uint64_t mac_audio_ms(void) {
    drain_audio();
    os_unfair_lock_lock(&audio_lock);
    uint64_t ms = pcm_len * 1000 / PCM_RATE;
    os_unfair_lock_unlock(&audio_lock);
    return ms;
}

// The buffer has one second left.
bool mac_audio_full(void) {
    drain_audio();
    os_unfair_lock_lock(&audio_lock);
    bool full = pcm_len + PCM_RATE > MAX_PCM16;
    os_unfair_lock_unlock(&audio_lock);
    return full;
}

// One adaptive multi-band speech level per 20 ms frame from `from_ms` on (computed incrementally once per frame).
size_t mac_levels(uint64_t from_ms, float *out, size_t cap) {
    drain_audio();
    os_unfair_lock_lock(&audio_lock);
    vad_advance_locked();
    uint64_t f0 = from_ms / 20;
    size_t n = 0;
    if (f0 < vad_frames) {
        n = (size_t)MIN((uint64_t)cap, vad_frames - f0);
        memcpy(out, vad_levels + f0, n * sizeof(float));
    }
    os_unfair_lock_unlock(&audio_lock);
    return n;
}

// The last 30 ms (480 samples @ 16 kHz), DC-removed dBFS.
float audio_loudness(void) {
    drain_audio();
    os_unfair_lock_lock(&audio_lock);
    const uint64_t n = 480;
    if (pcm_len < n) {
        os_unfair_lock_unlock(&audio_lock);
        return -120;
    }
    float buf[480];
    size_t got = pcm_copy_range_locked(pcm_len - n, pcm_len, buf);
    os_unfair_lock_unlock(&audio_lock);
    if (got < n) return -120;
    float mean = 0;
    vDSP_meanv(buf, 1, &mean, n);
    float neg = -mean;
    vDSP_vsadd(buf, 1, &neg, buf, 1, n);
    float rms = 0;
    vDSP_rmsqv(buf, 1, &rms, n);
    return 20 * log10f(rms + 1e-6f);
}

// Feeds a recording instead of the microphone, at the speed it was spoken, then releases the key.
bool mac_audio_file(const uint8_t *p, size_t n) {
    AVAudioFile *f = [[AVAudioFile alloc] initForReading:[NSURL fileURLWithPath:str(p, n)] error:nil];
    if (!f) return false;
    double file_rate = f.processingFormat.sampleRate;
    if (file_rate < 8000 || file_rate > MAX_RATE || f.length <= 0 || (uint64_t)f.length > (uint64_t)(file_rate * MAX_SECONDS)) return false;
    AVAudioPCMBuffer *b = [[AVAudioPCMBuffer alloc] initWithPCMFormat:f.processingFormat frameCapacity:(AVAudioFrameCount)f.length];
    if (![f readIntoBuffer:b error:nil]) return false;
    os_unfair_lock_lock(&audio_lock);
    atomic_store_explicit(&ring_w, 0, memory_order_release);
    atomic_store_explicit(&ring_r, 0, memory_order_release);
    pcm_len = 0;
    resampler_reset_locked(file_rate);
    os_unfair_lock_unlock(&audio_lock);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        uint64_t total = b.frameLength, step = (uint64_t)(file_rate / 100);
        CFTimeInterval t0 = CACurrentMediaTime();
        for (uint64_t at = 0; at < total; at += step) {
            uint64_t k = MIN(step, total - at);
            ring_push_rt(b.floatChannelData[0] + at, (UInt32)k);
            CFTimeInterval wait = t0 + (at + k) / file_rate - CACurrentMediaTime();
            if (wait > 0) usleep((useconds_t)(wait * 1e6));
        }
        post(EV_RELEASE, 0);
    });
    return true;
}

// ---- speech to text, one job at a time off the main thread ----
static dispatch_queue_t stt_queue;
static struct transcribe_session *stt;
static NSMutableDictionary<NSNumber *, NSString *> *texts;

// Dropping a job stops it, or keeps it from starting.
static uint64_t stt_job;
static _Atomic bool stt_stop;
static _Atomic bool app_closing;
static _Atomic bool app_closed;
static NSMutableSet<NSNumber *> *stt_dropped;
static bool stt_stopped(void *u) { return stt_stop || app_closing; }
void mac_stt_drop(uint64_t ident) {
    @synchronized(stt_dropped) {
        if (stt_job == ident) stt_stop = true;
        else [stt_dropped addObject:@(ident)];
    }
}

static NSString *deloop_tail(NSString *s) {
    if (!s.length) return s;
    NSArray<NSString *> *parts = [s componentsSeparatedByCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    NSMutableArray<NSString *> *words = [NSMutableArray arrayWithCapacity:parts.count];
    for (NSString *w in parts) if (w.length) [words addObject:w];
    NSUInteger n = words.count;
    if (n < 6) return s;
    for (NSUInteger k = 1; k <= 12 && k * 3 <= n; k++) {
        NSUInteger reps = 1;
        while ((reps + 1) * k <= n) {
            BOOL same = YES;
            for (NSUInteger j = 0; j < k; j++) {
                NSString *a = words[n - k + j];
                NSString *b = words[n - (reps + 1) * k + j];
                if (![a isEqualToString:b]) { same = NO; break; }
            }
            if (!same) break;
            reps++;
        }
        if (reps >= 3) {
            NSUInteger keep = n - (reps - 1) * k;
            return [[words subarrayWithRange:NSMakeRange(0, keep)] componentsJoinedByString:@" "];
        }
    }
    return s;
}

static bool stt_on_cpu;
static NSString *model_file_path;

static int open_stt_session(NSString *path, transcribe_backend_request backend) {
    if (stt) { transcribe_session_free(stt); stt = NULL; }
    struct transcribe_model_load_params lp;
    transcribe_model_load_params_init(&lp);
    lp.backend = backend;
    int st = transcribe_open(path.fileSystemRepresentation, &lp, NULL, &stt);
    if (st != TRANSCRIBE_OK || !stt) {
        stt = NULL;
        return st == TRANSCRIBE_OK ? TRANSCRIBE_ERR_BACKEND : st;
    }
    transcribe_set_abort_callback(stt, stt_stopped, NULL);
    struct transcribe_run_params p;
    transcribe_run_params_init(&p);
    p.transcript_style = TRANSCRIBE_TRANSCRIPT_STYLE_CLEAN;
    p.timestamps = TRANSCRIBE_TIMESTAMPS_NONE;
    float *silence = calloc(32000, sizeof(float));
    st = silence ? transcribe_run(stt, silence, 32000, &p) : TRANSCRIBE_ERR_OOM;
    free(silence);
    if (st != TRANSCRIBE_OK && st != TRANSCRIBE_ERR_ABORTED) {
        note([NSString stringWithFormat:@"speech model warmup failed (%s)", transcribe_status_string(st)]);
        transcribe_session_free(stt);
        stt = NULL;
        return st;
    }
    const char *be = transcribe_model_backend(transcribe_get_model(stt));
    stt_on_cpu = backend == TRANSCRIBE_BACKEND_CPU || (be && strcmp(be, "cpu") == 0);
    return TRANSCRIBE_OK;
}

static int find_quiet_split(const float *pcm, int n) {
    int lo = n / 3, hi = (n * 2) / 3;
    if (hi - lo < 320) return n / 2;
    float best_e = INFINITY;
    int best_i = n / 2;
    for (int i = lo; i <= hi; i += 160) {
        float e = 0;
        int end = MIN(i + 320, n);
        for (int j = i; j < end; j++) e += pcm[j] * pcm[j];
        if (e < best_e) { best_e = e; best_i = i + 160; }
    }
    return best_i;
}

static bool model_ready_flag, model_seen_flag, model_reloading_flag;
static NSDictionary *model_failed_meta;

static NSString *run_stt_inner(const float *pcm, int n, int depth) {
    if (!stt || n <= 0) return nil;
    float *padded = NULL;
    const float *in = pcm;
    int in_n = n;
    // Pad clips under 1.0 s with trailing silence to prevent short-clip hallucinations while preserving real short words.
    if (n < 16000) {
        padded = calloc(16000, sizeof(float));
        if (!padded) return nil;
        memcpy(padded, pcm, (size_t)n * sizeof(float));
        in = padded;
        in_n = 16000;
    }
    struct transcribe_run_params p;
    transcribe_run_params_init(&p);
    p.transcript_style = TRANSCRIBE_TRANSCRIPT_STYLE_CLEAN;
    p.timestamps = TRANSCRIBE_TIMESTAMPS_NONE;
    int status = transcribe_run(stt, in, in_n, &p);
    if (status == TRANSCRIBE_ERR_BACKEND && !stt_on_cpu && model_file_path.length) {
        note(@"speech model backend error, reloading on CPU");
        if (open_stt_session(model_file_path, TRANSCRIBE_BACKEND_CPU) == TRANSCRIBE_OK) {
            status = transcribe_run(stt, in, in_n, &p);
        } else {
            dispatch_async(dispatch_get_main_queue(), ^{
                model_ready_flag = false;
                model_failed_meta = nil;
                status_refresh();
                settings_refresh();
            });
            post(EV_READY, 0);
        }
    }
    free(padded);
    if (status == TRANSCRIBE_ERR_ABORTED) return nil;
    if (status == TRANSCRIBE_ERR_INPUT_TOO_LONG && depth == 0 && n > 32000) {
        int mid = find_quiet_split(pcm, n);
        NSString *a = run_stt_inner(pcm, mid, 1);
        NSString *b = run_stt_inner(pcm + mid, n - mid, 1);
        if (a.length && b.length) return [NSString stringWithFormat:@"%@ %@", a, b];
        return a.length ? a : b;
    }
    if (status != TRANSCRIBE_OK) {
        note([NSString stringWithFormat:@"speech model: %s", transcribe_status_string(status)]);
        // These two stop early but keep what was understood.
        if (status != TRANSCRIBE_ERR_OUTPUT_TRUNCATED && status != TRANSCRIBE_ERR_OUTPUT_REPETITION) return nil;
    }
    const char *t = transcribe_full_text(stt);
    NSString *out = t ? [@(t) stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet] : nil;
    if (status == TRANSCRIBE_ERR_OUTPUT_TRUNCATED || status == TRANSCRIBE_ERR_OUTPUT_REPETITION) out = deloop_tail(out);
    return out;
}

static NSString *run_stt(const float *pcm, int n) { return run_stt_inner(pcm, n, 0); }

// Metal aborts the process when a model is still loaded at exit.
void mac_close(void) {
    if (atomic_exchange(&app_closed, true)) return;
    app_closing = true;
    stt_stop = true;
    mic_close();
    mac_active(false);
    dispatch_sync(stt_queue, ^{
        if (stt) transcribe_session_free(stt);
        stt = NULL;
    });
    io_flush();
}

static void quiet(transcribe_log_level level, const char *msg, void *u) {}

bool model_is_ready(void) { return model_ready_flag; }
bool model_is_loading(void) { return !model_seen_flag || model_reloading_flag; }
static NSDictionary *model_file_meta(void) {
    if (!model_file_path.length) return nil;
    NSDictionary *a = [NSFileManager.defaultManager attributesOfItemAtPath:model_file_path error:nil];
    if (!a || a.fileSize == 0) return nil;
    return @{@"date" : a.fileModificationDate ?: NSDate.distantPast, @"size" : @(a.fileSize)};
}
uint64_t model_file_bytes(void) {
    NSDictionary *m = model_file_meta();
    return m ? [m[@"size"] unsignedLongLongValue] : 0;
}

static void load_model_async(NSString *path, NSDictionary *meta, bool initial) {
    dispatch_async(stt_queue, ^{
        static dispatch_once_t once;
        dispatch_once(&once, ^{
            // Disable ggml-metal's 5 ms residency heartbeat loop (~164 Hz idle wakeups); preserves mmap weights.
            setenv("GGML_METAL_NO_RESIDENCY", "1", 0);
            transcribe_log_set(quiet, NULL);
            transcribe_init_backends_default();
        });
        if (!stt) {
            int st = open_stt_session(path, TRANSCRIBE_BACKEND_AUTO);
            if (st == TRANSCRIBE_ERR_BACKEND) {
                open_stt_session(path, TRANSCRIBE_BACKEND_CPU);
            }
        }
        bool loaded = stt != NULL;
        dispatch_async(dispatch_get_main_queue(), ^{
            model_ready_flag = loaded;
            model_seen_flag = true;
            model_reloading_flag = false;
            model_failed_meta = loaded ? nil : meta;
            if (loaded) model_download_cancel(); // the file came another way
            status_refresh();
            settings_refresh();
            if (initial && ui_running) welcome_open_if_needed();
        });
        if (initial || loaded) post(EV_READY, loaded);
    });
}

void model_retry_load(void) {
    if (model_ready_flag || model_reloading_flag || !model_file_path.length) return;
    NSDictionary *meta = model_file_meta();
    if (!meta || [meta isEqual:model_failed_meta]) return;
    model_reloading_flag = true;
    status_refresh();
    settings_refresh();
    load_model_async(model_file_path, meta, false);
}

// Loads the model and runs it once on silence: the first run compiles the GPU programs, about 0.6 s.
void mac_stt_load(const uint8_t *p, size_t n) {
    NSString *path = str(p, n);
    model_file_path = [path copy];
    model_failed_meta = nil;
    load_model_async(path, model_file_meta(), true);
}
static double stt_used; // on stt_queue only
static double awake_or_not(void) { return clock_gettime_nsec_np(CLOCK_MONOTONIC) / 1e9; } // counts the Mac's sleep too
// After minutes without work, macOS takes the model out of GPU memory and the next run is up to 450 ms slower.
// One second of silence brings it back while the user speaks.
void mac_stt_wake(void) {
    dispatch_async(stt_queue, ^{
        if (app_closing || !stt || stt_on_cpu || awake_or_not() - stt_used < 60) return;
        @synchronized(stt_dropped) {
            stt_job = 0;
            stt_stop = false;
        }
        static const float silence[16000];
        struct transcribe_run_params p;
        transcribe_run_params_init(&p);
        p.transcript_style = TRANSCRIBE_TRANSCRIPT_STYLE_CLEAN;
        p.timestamps = TRANSCRIBE_TIMESTAMPS_NONE;
        transcribe_run(stt, silence, 16000, &p);
        stt_used = awake_or_not();
    });
}
void mac_stt(uint64_t ident, uint64_t from_ms, uint64_t to_ms) {
    drain_audio();
    NSMutableData *pcm = nil;
    os_unfair_lock_lock(&audio_lock);
    vad_advance_locked();
    uint64_t from = from_ms * PCM_RATE / 1000;
    uint64_t to = MIN(to_ms * PCM_RATE / 1000, pcm_len);
    // Trim leading/trailing dead silence on raw band-limited energy while keeping 160 ms (8 frames) padding on each side.
    uint64_t f0 = from / VAD_FRAME;
    uint64_t f1 = MIN((to + VAD_FRAME - 1) / VAD_FRAME, vad_frames);
    uint64_t first_sp = f1, last_sp = f0;
    for (uint64_t f = f0; f < f1; f++) {
        if (vad_raw[f] > 0.0015f) {
            if (first_sp == f1) first_sp = f;
            last_sp = f + 1;
        }
    }
    if (first_sp < f1 && last_sp > first_sp) {
        uint64_t pad = 8;
        uint64_t trim_f0 = first_sp > f0 + pad ? first_sp - pad : f0;
        uint64_t trim_f1 = last_sp + pad < f1 ? last_sp + pad : f1;
        uint64_t t_from = MAX(from, trim_f0 * VAD_FRAME);
        uint64_t t_to = MIN(to, trim_f1 * VAD_FRAME);
        if (t_to > t_from) { from = t_from; to = t_to; }
    }
    if (to > from) {
        pcm = [NSMutableData dataWithLength:(size_t)(to - from) * sizeof(float)];
        size_t got = pcm_copy_range_locked(from, to, (float *)pcm.mutableBytes);
        pcm.length = got * sizeof(float);
    }
    os_unfair_lock_unlock(&audio_lock);
    dispatch_async(stt_queue, ^{
        if (app_closing) return;
        bool dropped;
        @synchronized(stt_dropped) {
            dropped = [stt_dropped containsObject:@(ident)];
            [stt_dropped removeObject:@(ident)];
            if (dropped) return;
            stt_job = ident;
            stt_stop = false;
        }
        NSString *t = pcm.length && !app_closing ? run_stt((const float *)pcm.bytes, (int)(pcm.length / sizeof(float))) : nil;
        stt_used = awake_or_not();
        if (app_closing) return;
        @synchronized(texts) { texts[@(ident)] = t ?: @""; }
        post(EV_STT, ident);
    });
}

// ---- HTTPS through the system stack, with keys kept in the Keychain ----
static NSURLSession *web;
static NSMutableDictionary<NSString *, NSString *> *keys;
static NSMutableDictionary<NSNumber *, NSNumber *> *statuses;
static NSMutableDictionary<NSNumber *, NSURLSessionDataTask *> *http_tasks;
static NSMutableDictionary<NSString *, NSNumber *> *prewarm_at;
static NSMutableDictionary<NSString *, NSDictionary<NSString *, NSNumber *> *> *health;

NSDictionary<NSString *, NSNumber *> *provider_health(NSString *service) {
    if (!service.length) return nil;
    @synchronized(texts) { return health[service]; }
}

static NSString *const KEYCHAIN = @"dictation-relay";
static NSMutableDictionary<NSString *, NSString *> *bases;

static NSData *security(NSArray<NSString *> *arguments, NSString *input) {
    NSTask *t = [NSTask new];
    t.executableURL = [NSURL fileURLWithPath:@"/usr/bin/security"];
    t.arguments = arguments;
    NSPipe *in = [NSPipe pipe], *out = [NSPipe pipe];
    t.standardInput = in;
    t.standardOutput = out;
    t.standardError = NSFileHandle.fileHandleWithNullDevice;
    if (![t launchAndReturnError:nil]) return nil;
    [in.fileHandleForWriting writeData:[input ?: @"" dataUsingEncoding:NSUTF8StringEncoding] error:nil];
    [in.fileHandleForWriting closeFile];
    NSData *d = [out.fileHandleForReading readDataToEndOfFile];
    [t waitUntilExit];
    return t.terminationStatus == 0 ? d : nil;
}
static NSString *stored_key(NSString *service) {
    NSData *d = security(@[ @"find-generic-password", @"-s", KEYCHAIN, @"-a", service, @"-w" ], nil);
    NSString *k = d ? [[[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet] : nil;
    return k.length ? k : nil;
}
void mac_key(const uint8_t *p, size_t n, const uint8_t *u, size_t un) {
    bases[str(p, n)] = str(u, un);
    keys[str(p, n)] = stored_key(str(p, n));
}
bool key_known(NSString *service) { return keys[service] != nil; }
bool mac_has_key(const uint8_t *p, size_t n) { return key_known(str(p, n)); }
static NSMutableURLRequest *request_with(NSString *url, NSString *secret) {
    NSMutableURLRequest *r = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:url]];
    // Vercel, which serves the relay, has no HTTP/3: trying it first made a new connection 126 ms slower.
    r.assumesHTTP3Capable = !(bases[@"aius"] && [url hasPrefix:bases[@"aius"]]);
    [r setValue:[@"Bearer " stringByAppendingString:secret ?: @""] forHTTPHeaderField:@"Authorization"];
    [r setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    [r setValue:@"aius/0.1" forHTTPHeaderField:@"User-Agent"];
    return r;
}
static NSMutableURLRequest *request(NSString *url, NSString *service) { return request_with(url, keys[service]); }
void mac_prewarm(const uint8_t *u, size_t un) {
    NSString *base = str(u, un);
    if (!base.length) return;
    double now = CACurrentMediaTime();
    @synchronized(texts) {
        NSNumber *prev = prewarm_at[base];
        if (prev && now - prev.doubleValue < 3.0) return;
        prewarm_at[base] = @(now);
    }
    NSMutableURLRequest *r = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:[base stringByAppendingString:@"/models"]]];
    r.HTTPMethod = @"HEAD";
    r.assumesHTTP3Capable = YES;
    [r setValue:@"aius/0.1" forHTTPHeaderField:@"User-Agent"];
    if ([base isEqualToString:bases[@"aius"]] && keys[@"aius"]) { // the relay looks the account up now, not when the text is ready
        r = request([base stringByAppendingString:@"/models"], @"aius");
    }
    [[web dataTaskWithRequest:r completionHandler:^(NSData *d, NSURLResponse *res, NSError *e) {
        (void)d; (void)res; (void)e;
    }] resume];
}
void mac_cancel(uint64_t ident) {
    NSURLSessionDataTask *task = nil;
    @synchronized(texts) {
        task = http_tasks[@(ident)];
        [http_tasks removeObjectForKey:@(ident)];
    }
    [task cancel];
}
void mac_post(uint64_t ident, const uint8_t *u, size_t un, const uint8_t *k, size_t kn, const uint8_t *b, size_t bn) {
    NSString *service = str(k, kn);
    NSMutableURLRequest *r = request([str(u, un) stringByAppendingString:@"/chat/completions"], service);
    r.HTTPMethod = @"POST";
    r.HTTPBody = [NSData dataWithBytes:b length:bn];
    CFTimeInterval t0 = CACurrentMediaTime();
    NSURLSessionDataTask *task = [web dataTaskWithRequest:r completionHandler:^(NSData *d, NSURLResponse *res, NSError *e) {
        @synchronized(texts) { [http_tasks removeObjectForKey:@(ident)]; }
        if (e && [e.domain isEqualToString:NSURLErrorDomain] && e.code == NSURLErrorCancelled) return;
        int code = e ? -(int)labs(e.code) : (int)((NSHTTPURLResponse *)res).statusCode;
        int ms = (int)llround((CACurrentMediaTime() - t0) * 1000.0);
        @synchronized(texts) {
            texts[@(ident)] = (d ? [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding] : nil) ?: @"";
            statuses[@(ident)] = @(code);
            health[service] = @{@"ok" : @(code == 200), @"status" : @(code), @"ms" : @(ms), @"seen" : @YES};
        }
        post(EV_HTTP, ident);
    }];
    @synchronized(texts) { http_tasks[@(ident)] = task; }
    [task resume];
}
void key_save(NSString *service, NSString *key, void (^done)(NSString *)) {
    // The key goes on a command line read by `security`, so it may hold nothing that ends a word there.
    if ([key rangeOfString:@"^[A-Za-z0-9._-]{8,512}$" options:NSRegularExpressionSearch].location == NSNotFound) { dispatch_async(dispatch_get_main_queue(), ^{ done(@"Cette clé est mal formée"); }); return; }
    [[web dataTaskWithRequest:request_with([(bases[service] ?: @"") stringByAppendingString:@"/models"], key) completionHandler:^(NSData *d, NSURLResponse *r, NSError *e) {
        NSInteger status = ((NSHTTPURLResponse *)r).statusCode;
        NSString *why = e ? @"Pas de réponse, réessaie" : status == 403 && [service isEqualToString:@"aius"] ? @"Clé valide, mais ton compte n’est pas encore invité" : status == 401 || status == 403 ? @"Le service refuse cette clé" : status != 200 ? [NSString stringWithFormat:@"Le service répond %ld", (long)status] : nil;
        // Off the network queue, where a slow Keychain would hold back a dictation's answer.
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            NSString *trouble = why;
            if (!trouble) {
                // Through standard input: arguments can be read by every program on the Mac.
                security(@[ @"-i" ], [NSString stringWithFormat:@"add-generic-password -U -s %@ -a %@ -w %@\n", KEYCHAIN, service, key]);
                if (![stored_key(service) isEqual:key]) trouble = @"Le trousseau a refusé";
            }
            dispatch_async(dispatch_get_main_queue(), ^{
                if (!trouble) {
                    keys[service] = key;
                    @synchronized(texts) { [health removeObjectForKey:service]; }
                }
                done(trouble);
            });
        });
    }] resume];
}

static NSString *const CLEANUP = @"nettoyage";
bool cleanup_on(void) { return [NSUserDefaults.standardUserDefaults objectForKey:CLEANUP] ? [NSUserDefaults.standardUserDefaults boolForKey:CLEANUP] : true; }
void cleanup_set(bool on) { [NSUserDefaults.standardUserDefaults setBool:on forKey:CLEANUP]; }
bool mac_cleanup(void) { return cleanup_on(); }

int32_t mac_status(uint64_t ident) {
    @synchronized(texts) { int32_t s = statuses[@(ident)].intValue; [statuses removeObjectForKey:@(ident)]; return s; }
}
// Copies a result out and forgets it. Returns its size, or 0 when it does not fit.
size_t mac_take(uint64_t ident, uint8_t *out, size_t cap) {
    NSData *d;
    @synchronized(texts) { d = [texts[@(ident)] dataUsingEncoding:NSUTF8StringEncoding]; [texts removeObjectForKey:@(ident)]; }
    if (d.length > cap) return 0;
    if (d.length) memcpy(out, d.bytes, d.length);
    return d.length;
}

// ---- paste into the front app: layout-aware ⌘V, promise-safe snapshot, lazy read-receipt restore ----
static int cached_v_keycode = -1;
static void on_input_source_changed(CFNotificationCenterRef c, void *o, CFNotificationName n, const void *obj, CFDictionaryRef u) {
    (void)c; (void)o; (void)n; (void)obj; (void)u;
    cached_v_keycode = -1;
}

static int find_v_in_source(TISInputSourceRef src) {
    if (!src) return -1;
    CFDataRef data = (CFDataRef)TISGetInputSourceProperty(src, kTISPropertyUnicodeKeyLayoutData);
    if (!data) return -1;
    const UCKeyboardLayout *layout = (const UCKeyboardLayout *)CFDataGetBytePtr(data);
    UInt32 kbdType = LMGetKbdType();
    for (UInt16 kc = 0; kc < 128; kc++) {
        UInt32 dead = 0;
        UniChar chars[8] = {0};
        UniCharCount len = 0;
        if (UCKeyTranslate(layout, kc, kUCKeyActionDisplay, (cmdKey >> 8), kbdType, kUCKeyTranslateNoDeadKeysMask, &dead, 8, &len, chars) == noErr && len == 1) {
            if (chars[0] == 'v' || chars[0] == 'V') return (int)kc;
        }
    }
    return -1;
}

static CGKeyCode paste_v_keycode(void) {
    if (cached_v_keycode >= 0) return (CGKeyCode)cached_v_keycode;
    TISInputSourceRef cur = TISCopyCurrentKeyboardLayoutInputSource();
    int kc = find_v_in_source(cur);
    if (cur) CFRelease(cur);
    if (kc < 0) {
        TISInputSourceRef ascii = TISCopyCurrentASCIICapableKeyboardLayoutInputSource();
        kc = find_v_in_source(ascii);
        if (ascii) CFRelease(ascii);
    }
    cached_v_keycode = kc >= 0 ? kc : kVK_ANSI_V;
    return (CGKeyCode)cached_v_keycode;
}

static BOOL is_promise_uti(NSString *t) {
    NSString *low = t.lowercaseString;
    return [low containsString:@"promise"] || [low isEqualToString:@"com.apple.finder.promisehfs"] || [low isEqualToString:@"nsfilespromisepboardtype"];
}

static NSDictionary<NSString *, NSNumber *> *pasteboard_flags(NSPasteboard *pb) {
    NSMutableDictionary<NSString *, NSNumber *> *out = [NSMutableDictionary new];
    PasteboardRef cpb = NULL;
    if (PasteboardCreate((__bridge CFStringRef)pb.name, &cpb) != noErr || !cpb) return out;
    PasteboardSynchronize(cpb);
    ItemCount count = 0;
    if (PasteboardGetItemCount(cpb, &count) == noErr) {
        for (ItemCount idx = 1; idx <= count; idx++) {
            PasteboardItemID iid = 0;
            if (PasteboardGetItemIdentifier(cpb, idx, &iid) != noErr) continue;
            CFArrayRef flavors = NULL;
            if (PasteboardCopyItemFlavors(cpb, iid, &flavors) != noErr || !flavors) continue;
            for (CFIndex f = 0; f < CFArrayGetCount(flavors); f++) {
                CFStringRef ft = (CFStringRef)CFArrayGetValueAtIndex(flavors, f);
                PasteboardFlavorFlags flags = 0;
                if (PasteboardGetItemFlavorFlags(cpb, iid, ft, &flags) == noErr) out[(__bridge NSString *)ft] = @(flags);
            }
            CFRelease(flavors);
        }
    }
    CFRelease(cpb);
    return out;
}

static NSArray<NSPasteboardItem *> *snapshot_pasteboard(NSPasteboard *pb, BOOL *valid) {
    NSArray<NSPasteboardType> *pb_types = pb.types;
    // Universal Clipboard remote items can block dataForType: for seconds; skip snapshot instead of stalling.
    if ([pb_types containsObject:@"com.apple.is-remote-clipboard"]) { *valid = NO; return nil; }
    NSArray<NSPasteboardItem *> *items = pb.pasteboardItems;
    if (!items) { *valid = NO; return nil; }
    *valid = YES;
    NSDictionary<NSString *, NSNumber *> *flags = pasteboard_flags(pb);
    NSMutableArray<NSPasteboardItem *> *out = [NSMutableArray new];
    size_t total = 0;
    for (NSPasteboardItem *it in items) {
        NSPasteboardItem *copy = [NSPasteboardItem new];
        BOOL any = NO, has_png = [it.types containsObject:NSPasteboardTypePNG];
        for (NSPasteboardType t in it.types) {
            if ([t isEqualToString:@"com.apple.is-remote-clipboard"]) { *valid = NO; return nil; }
            if (is_promise_uti(t)) continue;
            // Skip redundant uncompressed TIFF when the same item already carries lossless PNG.
            if (has_png && [t isEqualToString:NSPasteboardTypeTIFF]) continue;
            NSNumber *f = flags[t];
            if (f && (f.unsignedIntValue & kPasteboardFlavorPromised)) continue;
            NSData *d = [it dataForType:t];
            if (!d) continue;
            if (total + d.length > SNAPSHOT_MAX_BYTES) {
                note([NSString stringWithFormat:@"clipboard flavor %@ skipped (%zu bytes over cap)", t, (size_t)d.length]);
                continue;
            }
            [copy setData:d forType:t];
            total += d.length;
            any = YES;
        }
        if (any) [out addObject:copy];
    }
    // If the clipboard had items we could not save at all, do not wipe to empty on restore.
    if (items.count > 0 && out.count == 0) *valid = NO;
    return out;
}

static void post_cmd_v(CGKeyCode v_code) {
    // Private event source avoids leaking Command into combined session state; NX_DEVICELCMDKEYMASK is required by Flutter.
    CGEventSourceRef src = CGEventSourceCreate(kCGEventSourceStatePrivate);
    CGEventFlags flags = kCGEventFlagMaskCommand | NX_DEVICELCMDKEYMASK;
    CGEventRef v_down = CGEventCreateKeyboardEvent(src, v_code, true);
    CGEventSetFlags(v_down, flags);
    CGEventSetIntegerValueField(v_down, kCGEventSourceUserData, PASTE_EVENT_TAG);
    CGEventRef v_up = CGEventCreateKeyboardEvent(src, v_code, false);
    CGEventSetFlags(v_up, flags);
    CGEventSetIntegerValueField(v_up, kCGEventSourceUserData, PASTE_EVENT_TAG);
    CGEventPost(kCGSessionEventTap, v_down);
    CGEventPost(kCGSessionEventTap, v_up);
    CFRelease(v_down);
    CFRelease(v_up);
    if (src) CFRelease(src);
}

@interface PasteSession : NSObject <NSPasteboardItemDataProvider>
@property(nonatomic) BOOL active, savedValid, posted, earlyRead, consumed;
@property(nonatomic, strong) NSArray<NSPasteboardItem *> *savedItems;
@property(nonatomic, copy) NSString *text;
@property(nonatomic) uint64_t txId;
@property(nonatomic) NSInteger expectedCount;
@property(nonatomic, strong) NSTimer *restoreTimer, *fallbackTimer;
@end

@implementation PasteSession
- (void)cancelTimers {
    [self.restoreTimer invalidate];
    self.restoreTimer = nil;
    [self.fallbackTimer invalidate];
    self.fallbackTimer = nil;
}
- (void)writeKeep:(NSString *)s {
    NSPasteboard *pb = NSPasteboard.generalPasteboard;
    NSPasteboardItem *keep = [NSPasteboardItem new];
    [keep setString:s forType:NSPasteboardTypeString];
    [keep setString:@"" forType:@"org.nspasteboard.AutoGeneratedType"];
    [pb clearContents];
    [pb writeObjects:@[ keep ]];
}
- (void)scheduleRestore:(uint64_t)tx delay:(NSTimeInterval)delay {
    [self.restoreTimer invalidate];
    __weak PasteSession *me = self;
    self.restoreTimer = [NSTimer scheduledTimerWithTimeInterval:delay repeats:NO block:^(NSTimer *t) {
        PasteSession *p = me;
        if (!p || p.txId != tx) return;
        NSPasteboard *gpb = NSPasteboard.generalPasteboard;
        if (gpb.changeCount == p.expectedCount && p.savedValid) {
            [gpb clearContents];
            if (p.savedItems.count) {
                NSMutableArray<NSPasteboardItem *> *restored = [NSMutableArray new];
                for (NSUInteger i = 0; i < p.savedItems.count; i++) {
                    NSPasteboardItem *src = p.savedItems[i], *c = [NSPasteboardItem new];
                    for (NSPasteboardType uti in src.types) {
                        NSData *d = [src dataForType:uti];
                        if (d) [c setData:d forType:uti];
                    }
                    if (i == 0) {
                        [c setString:@"" forType:@"org.nspasteboard.TransientType"];
                        [c setString:@"" forType:@"org.nspasteboard.AutoGeneratedType"];
                    }
                    [restored addObject:c];
                }
                [gpb writeObjects:restored];
            }
        }
        p.active = NO;
        p.savedItems = nil;
    }];
}
- (void)paste:(NSString *)s {
    [self cancelTimers];
    NSPasteboard *pb = NSPasteboard.generalPasteboard;
    if (!AXIsProcessTrusted() || !CGPreflightPostEventAccess()) {
        self.active = NO;
        self.savedItems = nil;
        [self writeKeep:s];
        note(@"copied to clipboard (accessibility unavailable)");
        return;
    }
    if (!self.active) {
        BOOL valid = NO;
        self.savedItems = snapshot_pasteboard(pb, &valid);
        self.savedValid = valid;
        self.active = YES;
    }
    uint64_t tx = ++self.txId;
    self.text = s;
    self.posted = NO;
    self.earlyRead = NO;
    self.consumed = NO;
    NSPasteboardItem *item = [NSPasteboardItem new];
    [item setDataProvider:self forTypes:@[ NSPasteboardTypeString ]];
    [item setString:@"" forType:@"org.nspasteboard.TransientType"];
    [item setString:@"" forType:@"org.nspasteboard.ConcealedType"];
    [item setString:@"" forType:@"org.nspasteboard.AutoGeneratedType"];
    [pb prepareForNewContentsWithOptions:NSPasteboardContentsCurrentHostOnly];
    [pb writeObjects:@[ item ]];
    self.expectedCount = pb.changeCount;

    CGKeyCode kc = paste_v_keycode();
    self.posted = YES;
    post_cmd_v(kc);
    if (self.earlyRead) {
        // A clipboard manager already materialized the promise before ⌘V; keep the transcript rather than racing a stale restore.
        self.consumed = YES;
        self.active = NO;
        self.savedItems = nil;
        return;
    }

    __weak PasteSession *me = self;
    self.fallbackTimer = [NSTimer scheduledTimerWithTimeInterval:1.5 repeats:NO block:^(NSTimer *t) {
        PasteSession *p = me;
        if (!p || p.txId != tx || p.consumed) return;
        if (NSPasteboard.generalPasteboard.changeCount == p.expectedCount) {
            [p writeKeep:p.text ?: @""];
            note(@"paste unread after 1500 ms, kept on clipboard");
        }
        p.active = NO;
        p.savedItems = nil;
    }];
}
- (void)pasteboard:(NSPasteboard *)pb item:(NSPasteboardItem *)item provideDataForType:(NSPasteboardType)type {
    if (![type isEqualToString:NSPasteboardTypeString]) return;
    [item setString:self.text ?: @"" forType:type];
    if (!self.posted) { self.earlyRead = YES; return; }
    self.consumed = YES;
    [self.fallbackTimer invalidate];
    self.fallbackTimer = nil;
    [self scheduleRestore:self.txId delay:0.2];
}
@end
static PasteSession *paster;

void mac_paste(const uint8_t *p, size_t n) {
    if (!paster) paster = [PasteSession new];
    [paster paste:str(p, n)];
}

// ---- the menu bar ----
static uint32_t ui_overlay_state;
static NSStatusItem *item;

static bool prereqs_missing(void) {
    bool mic_ok = [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeAudio] == AVAuthorizationStatusAuthorized;
    bool ax_ok = AXIsProcessTrusted();
    bool mod_ok = !model_seen_flag || model_ready_flag;
    return !mic_ok || !ax_ok || !mod_ok;
}

void status_refresh(void) {
    if (!item.button) return;
    item.button.appearsDisabled = prereqs_missing();
}

void status_set_overlay(uint32_t state) {
    ui_overlay_state = state;
    status_refresh();
}

@interface Menu : NSObject <NSMenuDelegate, NSApplicationDelegate>
@end
@implementation Menu
- (void)quit { post(EV_QUIT, 0); }
- (void)page:(NSMenuItem *)i { settings_open(i.tag); }
- (void)open_welcome { welcome_open(); }
- (void)copy_last {
    NSString *s = latest_dictation_text();
    if (!s.length) return;
    [NSPasteboard.generalPasteboard clearContents];
    [NSPasteboard.generalPasteboard setString:s forType:NSPasteboardTypeString];
}
- (void)toggle_cleanup { cleanup_set(!cleanup_on()); }
- (void)menuNeedsUpdate:(NSMenu *)m {
    status_refresh();
    [m removeAllItems];
    bool mic_ok = [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeAudio] == AVAuthorizationStatusAuthorized;
    bool ax_ok = AXIsProcessTrusted();
    bool mod_loading = model_is_loading();
    bool mod_missing = !mod_loading && !model_ready_flag;
    NSString *headline = @"Prêt";
    NSColor *dot = [NSColor colorWithSRGBRed:0.498 green:0.827 blue:0.647 alpha:1];
    if (mod_loading) { headline = @"Chargement du modèle…"; dot = [NSColor colorWithSRGBRed:0.541 green:0.643 blue:0.769 alpha:1]; }
    else if (mod_missing) { headline = @"Modèle vocal absent"; dot = [NSColor colorWithSRGBRed:0.941 green:0.706 blue:0.620 alpha:1]; }
    else if (!mic_ok || !ax_ok) { headline = @"Autorisation manquante"; dot = [NSColor colorWithSRGBRed:0.941 green:0.706 blue:0.620 alpha:1]; }
    else if (ui_overlay_state == 1) { headline = @"Écoute…"; }
    else if (ui_overlay_state == 2) { headline = @"Nettoyage…"; }

    NSMenuItem *head = [[NSMenuItem alloc] initWithTitle:@"" action:nil keyEquivalent:@""];
    NSMutableAttributedString *attr = [[NSMutableAttributedString alloc] initWithString:[NSString stringWithFormat:@"●  %@\n%@", headline, shortcut_hint()]];
    [attr addAttributes:@{NSForegroundColorAttributeName : dot, NSFontAttributeName : [NSFont systemFontOfSize:10]} range:NSMakeRange(0, 1)];
    [attr addAttributes:@{NSForegroundColorAttributeName : NSColor.labelColor, NSFontAttributeName : [NSFont systemFontOfSize:13 weight:NSFontWeightMedium]} range:NSMakeRange(3, headline.length)];
    [attr addAttributes:@{NSForegroundColorAttributeName : NSColor.secondaryLabelColor, NSFontAttributeName : [NSFont systemFontOfSize:11]} range:NSMakeRange(4 + headline.length, attr.length - 4 - headline.length)];
    head.attributedTitle = attr;
    [m addItem:head];

    if (mod_missing || !mic_ok || !ax_ok) {
        NSMenuItem *cfg = [m addItemWithTitle:@"Configurer Aius…" action:@selector(open_welcome) keyEquivalent:@""];
        cfg.target = self;
    }

    [m addItem:NSMenuItem.separatorItem];

    NSString *last = latest_dictation_text();
    NSMenuItem *copy = [[NSMenuItem alloc] initWithTitle:last.length ? @"Copier la dernière dictée" : @"Aucune dictée récente"
                                                  action:last.length ? @selector(copy_last) : nil
                                           keyEquivalent:@""];
    copy.target = self;
    if (last.length) {
        NSString *top = @"Copier la dernière dictée";
        NSString *flat = [[last componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet] componentsJoinedByString:@" "];
        NSString *snippet = flat;
        if (flat.length > 42) {
            NSUInteger cut = [flat rangeOfComposedCharacterSequenceAtIndex:41].location;
            snippet = [[flat substringToIndex:cut] stringByAppendingString:@"…"];
        }
        NSMutableAttributedString *ca = [[NSMutableAttributedString alloc] initWithString:[NSString stringWithFormat:@"%@\n\"%@\"", top, snippet]];
        [ca addAttributes:@{NSFontAttributeName : [NSFont systemFontOfSize:13]} range:NSMakeRange(0, top.length)];
        [ca addAttributes:@{NSForegroundColorAttributeName : NSColor.secondaryLabelColor, NSFontAttributeName : [NSFont systemFontOfSize:11]} range:NSMakeRange(top.length + 1, ca.length - top.length - 1)];
        copy.attributedTitle = ca;
    }
    [m addItem:copy];

    NSString *active_svc = key_known(@"aius") ? @"Aius" : key_known(@"cerebras") ? @"Cerebras" : key_known(@"groq") ? @"Groq" : nil;
    NSString *clean_title = (cleanup_on() && active_svc) ? [NSString stringWithFormat:@"Nettoyer le texte (%@)", active_svc] : @"Nettoyer le texte";
    NSMenuItem *clean = [m addItemWithTitle:clean_title action:@selector(toggle_cleanup) keyEquivalent:@""];
    clean.target = self;
    clean.state = cleanup_on() ? NSControlStateValueOn : NSControlStateValueOff;

    [m addItem:NSMenuItem.separatorItem];
    NSArray *pages = @[ @"Général…", @"Dictionnaire…", @"Historique…", @"Nettoyage…" ];
    for (NSInteger i = PAGE_GENERAL; i <= PAGE_CLEANUP; i++) {
        NSMenuItem *p = [m addItemWithTitle:pages[(NSUInteger)i] action:@selector(page:) keyEquivalent:i == PAGE_GENERAL ? @"," : @""];
        p.target = self;
        p.tag = i;
    }
    [m addItem:NSMenuItem.separatorItem];
    [m addItemWithTitle:@"Quitter" action:@selector(quit) keyEquivalent:@"q"].target = self;
}
// Opening the app again while it runs.
- (BOOL)applicationShouldHandleReopen:(NSApplication *)a hasVisibleWindows:(BOOL)v {
    if (prereqs_missing()) welcome_open();
    else settings_open(PAGE_GENERAL);
    return NO;
}
- (NSApplicationTerminateReply)applicationShouldTerminate:(NSApplication *)sender {
    (void)sender;
    mac_close();
    return NSTerminateNow;
}
@end
/// The icon's ribbon A as a flat shape. The menu bar gives it the colour of its neighbours.
static NSImage *bar_icon(void) {
    NSImage *flat = [NSImage imageWithSize:NSMakeSize(18, 18) flipped:YES drawingHandler:^BOOL(NSRect r) {
        // Measured on icon/source.png, where the letter goes from 250 to 770.
        NSAffineTransform *t = [NSAffineTransform transform];
        [t translateXBy:r.size.width / 2 yBy:r.size.height / 2];
        [t scaleBy:r.size.width * 14 / 18 / 520];
        [t translateXBy:-512 yBy:-510];
        [t concat];
        NSRectClip(NSMakeRect(200, 250, 624, 520)); // flat top and feet
        NSBezierPath *a = [NSBezierPath bezierPath];
        a.lineWidth = 86;
        [a moveToPoint:NSMakePoint(286, 820)];
        [a lineToPoint:NSMakePoint(516, 210)];
        [a moveToPoint:NSMakePoint(485, 210)];
        [a lineToPoint:NSMakePoint(640, 600)];
        [a moveToPoint:NSMakePoint(385, 625)];
        [a curveToPoint:NSMakePoint(612, 578) controlPoint1:NSMakePoint(470, 668) controlPoint2:NSMakePoint(540, 560)];
        [a curveToPoint:NSMakePoint(742, 820) controlPoint1:NSMakePoint(680, 596) controlPoint2:NSMakePoint(700, 700)];
        [a stroke];
        return YES;
    }];
    flat.template = YES;
    flat.accessibilityDescription = @"Aius";
    return flat;
}
static Menu *menu_target;
static dispatch_source_t sigterm_src, sigint_src;

static void install_lifecycle_handlers(bool ui) {
    signal(SIGTERM, SIG_IGN);
    signal(SIGINT, SIG_IGN);
    sigterm_src = dispatch_source_create(DISPATCH_SOURCE_TYPE_SIGNAL, SIGTERM, 0, dispatch_get_main_queue());
    dispatch_source_set_event_handler(sigterm_src, ^{ post(EV_QUIT, 0); });
    dispatch_resume(sigterm_src);
    sigint_src = dispatch_source_create(DISPATCH_SOURCE_TYPE_SIGNAL, SIGINT, 0, dispatch_get_main_queue());
    dispatch_source_set_event_handler(sigint_src, ^{ post(EV_QUIT, 0); });
    dispatch_resume(sigint_src);
    mem_pressure_src = dispatch_source_create(DISPATCH_SOURCE_TYPE_MEMORYPRESSURE, 0, DISPATCH_MEMORYPRESSURE_WARN | DISPATCH_MEMORYPRESSURE_CRITICAL, dispatch_get_main_queue());
    dispatch_source_set_event_handler(mem_pressure_src, ^{
        if (!mic_active) {
            mic_stop_hw();
            os_unfair_lock_lock(&audio_lock);
            pcm_reclaim_locked();
            os_unfair_lock_unlock(&audio_lock);
        }
    });
    dispatch_resume(mem_pressure_src);
    if (!ui) return;
    AudioObjectPropertyAddress def_addr = {kAudioHardwarePropertyDefaultInputDevice, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
    AudioObjectAddPropertyListenerBlock(kAudioObjectSystemObject, &def_addr, dispatch_get_main_queue(), ^(UInt32 n, const AudioObjectPropertyAddress *a) {
        (void)n; (void)a;
        if (!mic_active) {
            mic_destroy();
            mic_prewarm_if_ready();
        }
    });
    CFNotificationCenterAddObserver(CFNotificationCenterGetDistributedCenter(), NULL, on_input_source_changed,
                                    kTISNotifySelectedKeyboardInputSourceChanged, NULL, CFNotificationSuspensionBehaviorDeliverImmediately);
    NSNotificationCenter *ws = NSWorkspace.sharedWorkspace.notificationCenter;
    [ws addObserverForName:NSWorkspaceWillSleepNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *n) {
        (void)n;
        shortcut_reset();
        if (mic_active) post(EV_CANCEL, 1);
        else mic_close();
        io_flush();
    }];
    [ws addObserverForName:NSWorkspaceDidWakeNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *n) {
        (void)n;
        shortcut_reset();
        if (!mic_active) {
            mic_close();
            mic_prewarm_if_ready();
        }
    }];
    [ws addObserverForName:NSWorkspaceSessionDidResignActiveNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *n) {
        (void)n;
        shortcut_reset();
        if (mic_active) post(EV_CANCEL, 1);
        else mic_close();
    }];
    [ws addObserverForName:NSWorkspaceWillPowerOffNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *n) {
        (void)n;
        post(EV_QUIT, 0);
    }];
}

void mac_init(bool ui) {
    ui_running = ui;
    queue = [NSMutableArray new];
    texts = [NSMutableDictionary new];
    stt_dropped = [NSMutableSet new];
    statuses = [NSMutableDictionary new];
    http_tasks = [NSMutableDictionary new];
    prewarm_at = [NSMutableDictionary new];
    health = [NSMutableDictionary new];
    keys = [NSMutableDictionary new];
    bases = [NSMutableDictionary new];
    ring_buf = mmap(NULL, (size_t)RING_CAP * sizeof(float), PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    if (ring_buf != MAP_FAILED) memset(ring_buf, 0, (size_t)RING_CAP * sizeof(float)); // pre-fault so RT callback never faults
    else ring_buf = calloc(RING_CAP, sizeof(float));
    stt_queue = dispatch_queue_create("aius.stt", dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INITIATED, 0));
    NSURLSessionConfiguration *c = NSURLSessionConfiguration.ephemeralSessionConfiguration;
    c.URLCache = nil;
    c.requestCachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
    c.waitsForConnectivity = NO;
    c.networkServiceType = NSURLNetworkServiceTypeResponsiveData;
    c.timeoutIntervalForRequest = 15;
    web = [NSURLSession sessionWithConfiguration:c];
    [NSApplication sharedApplication];
    [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
    [NSApp finishLaunching];
    install_lifecycle_handlers(ui);
    if (!ui) return;
    overlay_make();
    // Without this menu, copy and paste do nothing in the settings window.
    NSMenu *bar = [NSMenu new], *edit = [[NSMenu alloc] initWithTitle:@"Édition"];
    [edit addItemWithTitle:@"Annuler" action:@selector(undo:) keyEquivalent:@"z"];
    [edit addItemWithTitle:@"Couper" action:@selector(cut:) keyEquivalent:@"x"];
    [edit addItemWithTitle:@"Copier" action:@selector(copy:) keyEquivalent:@"c"];
    [edit addItemWithTitle:@"Coller" action:@selector(paste:) keyEquivalent:@"v"];
    [edit addItemWithTitle:@"Tout sélectionner" action:@selector(selectAll:) keyEquivalent:@"a"];
    [edit addItemWithTitle:@"Fermer" action:@selector(performClose:) keyEquivalent:@"w"];
    [bar addItemWithTitle:@"Édition" action:nil keyEquivalent:@""].submenu = edit;
    NSApp.mainMenu = bar;
    menu_target = [Menu new];
    NSApp.delegate = menu_target;
    item = [NSStatusBar.systemStatusBar statusItemWithLength:NSSquareStatusItemLength];
    item.button.image = bar_icon();
    NSMenu *m = [NSMenu new];
    m.delegate = menu_target;
    item.menu = m;
    status_refresh();
    mic_prewarm_if_ready();
}

// Waits up to `ms` for the next event while the interface keeps running (`ms == 0` waits indefinitely without polling).
uint32_t mac_next(uint32_t ms, uint64_t *ident, bool ui) {
    @autoreleasepool {
        if (ui) shortcut_try();
        NSDate *until = ms == 0 ? NSDate.distantFuture : [NSDate dateWithTimeIntervalSinceNow:ms / 1000.0];
        for (;;) {
            @synchronized(queue) {
                if (queue.count) {
                    NSArray *e = queue[0];
                    [queue removeObjectAtIndex:0];
                    *ident = [e[1] unsignedLongLongValue];
                    return [e[0] unsignedIntValue];
                }
            }
            NSEvent *e = [NSApp nextEventMatchingMask:NSEventMaskAny untilDate:until inMode:NSDefaultRunLoopMode dequeue:YES];
            if (!e) return EV_NONE;
            [NSApp sendEvent:e];
        }
    }
}
