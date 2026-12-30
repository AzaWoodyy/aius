// Downloads the speech model when the user asks for it. The file is put in place only when it is the expected one.
#import <CommonCrypto/CommonDigest.h>
#include <fcntl.h>
#include <stdatomic.h>
#include <stdio.h>
#include <unistd.h>
#include "native.h"

/// One fixed version of the file, so that its SHA-256 stays true.
static NSString *model_url = @"https://huggingface.co/handy-computer/cohere-transcribe-2.0-nano-gguf/resolve/e964315c3683c5c767418452ccce0819f455ac11/cohere-transcribe-2.0-nano-Q8_0.gguf";
static NSString *model_sha256 = @"2afb16bce03e75f2c25aefc3dbc0eaba8734a98a6ddb3bba50147d6b6fcbcd89";

// Main thread only, except `got`.
static NSURLSessionDownloadTask *download;
static NSString *download_error;
static NSData *download_rest; // what macOS needs to go on after a cut
static _Atomic int64_t got;

static NSString *sha256(NSURL *file) {
    int fd = open(file.fileSystemRepresentation, O_RDONLY);
    if (fd < 0) return nil;
    CC_SHA256_CTX c;
    CC_SHA256_Init(&c);
    NSMutableData *buf = [NSMutableData dataWithLength:1 << 20];
    ssize_t n;
    while ((n = read(fd, buf.mutableBytes, buf.length)) > 0) CC_SHA256_Update(&c, buf.bytes, (CC_LONG)n);
    close(fd);
    if (n < 0) return nil;
    uint8_t d[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256_Final(d, &c);
    NSMutableString *s = [NSMutableString new];
    for (size_t i = 0; i < sizeof d; i++) [s appendFormat:@"%02x", d[i]];
    return s;
}

/// Nil once the file is in place, or what went wrong.
static NSString *install(NSURL *file, NSURLResponse *response) {
    NSInteger status = [response isKindOfClass:NSHTTPURLResponse.class] ? ((NSHTTPURLResponse *)response).statusCode : 0;
    if (status != 200 && status != 206) return [NSString stringWithFormat:@"Le serveur a répondu %ld · réessaie plus tard", (long)status];
    if (![sha256(file) isEqual:model_sha256]) return @"Fichier incomplet ou modifié · réessaie";
    NSString *to = data_path(@"model.gguf"), *part = data_path(@"model.gguf.part");
    NSFileManager *fm = NSFileManager.defaultManager;
    [fm createDirectoryAtPath:to.stringByDeletingLastPathComponent withIntermediateDirectories:YES attributes:@{NSFilePosixPermissions : @0700} error:nil];
    [fm removeItemAtPath:part error:nil];
    // A rename, so the app never sees half a file.
    if (![fm moveItemAtPath:file.path toPath:part error:nil] || rename(part.fileSystemRepresentation, to.fileSystemRepresentation) != 0) {
        [fm removeItemAtPath:part error:nil];
        return @"Impossible d’écrire le fichier · vérifie l’espace libre";
    }
    return nil;
}

@interface ModelDownload : NSObject <NSURLSessionDownloadDelegate>
@end
@implementation ModelDownload {
    NSString *why; // on the session's queue
}
- (void)URLSession:(NSURLSession *)s downloadTask:(NSURLSessionDownloadTask *)t didWriteData:(int64_t)n totalBytesWritten:(int64_t)sum totalBytesExpectedToWrite:(int64_t)all {
    int64_t before = atomic_exchange(&got, sum);
    if (sum / 5000000 != before / 5000000) dispatch_async(dispatch_get_main_queue(), ^{ settings_refresh(); });
}
- (void)URLSession:(NSURLSession *)s downloadTask:(NSURLSessionDownloadTask *)t didFinishDownloadingToURL:(NSURL *)file {
    why = install(file, t.response);
}
- (void)URLSession:(NSURLSession *)s task:(NSURLSessionTask *)t didCompleteWithError:(NSError *)e {
    NSData *rest = e.userInfo[NSURLSessionDownloadTaskResumeData];
    NSString *said = e ? (e.code == NSURLErrorNotConnectedToInternet ? @"Pas de connexion · réessaie" : @"Téléchargement coupé · réessaie") : why;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (download != t) return; // cancelled
        download = nil;
        download_rest = rest;
        download_error = said;
        note(said ? [@"model download failed: " stringByAppendingString:said] : @"model downloaded");
        if (!said) model_retry_load();
        settings_refresh();
    });
    [s finishTasksAndInvalidate];
}
@end

void model_download_start(void) {
    if (download) return;
    NSURLSession *s = [NSURLSession sessionWithConfiguration:NSURLSessionConfiguration.ephemeralSessionConfiguration delegate:[ModelDownload new] delegateQueue:nil];
    download = download_rest ? [s downloadTaskWithResumeData:download_rest] : [s downloadTaskWithURL:[NSURL URLWithString:model_url]];
    download_rest = nil;
    download_error = nil;
    got = 0;
    [download resume];
    settings_refresh();
}

void model_download_cancel(void) {
    NSURLSessionDownloadTask *t = download;
    download = nil;
    [t cancel];
    settings_refresh();
}

bool model_downloading(void) { return download != nil; }

NSString *model_download_status(void) {
    if (!download) return download_error;
    int64_t mb = got / 1000000;
    return mb >= MODEL_MB ? @"Vérification…" : [NSString stringWithFormat:@"%lld Mo sur %d", mb, MODEL_MB];
}
