// The model download against a local server (tests/model_server.py): good, altered, missing, cut and cancelled files.
#include "../native/model.m"
static NSString *dir;
static int loads, failed;
NSString *data_path(NSString *n) { return [dir stringByAppendingPathComponent:n]; }
void note(NSString *s) {}
void settings_refresh(void) {}
void model_retry_load(void) { loads++; }
static void ck(const char *name, bool ok) { printf("%s %s\n", ok ? "ok  " : "FAIL", name); failed += !ok; }
static void spin(double s) { [NSRunLoop.mainRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:s]]; }
static void finish(void) { for (int i = 0; i < 500 && model_downloading(); i++) spin(.02); }
static NSData *placed(void) { return [NSData dataWithContentsOfFile:data_path(@"model.gguf")]; }
int main(int n, char **v) {
    @autoreleasepool {
        NSString *base = @(v[1]);
        dir = [@(v[2]) stringByAppendingPathComponent:@"Aius"];
        [NSFileManager.defaultManager removeItemAtPath:dir error:nil];
        model_sha256 = @(v[3]);

        model_url = [base stringByAppendingString:@"/missing"];
        model_download_start();
        ck("a download says that it runs", model_downloading() && [model_download_status() containsString:@"Mo sur"]);
        finish();
        ck("a missing file is reported and nothing is written", [model_download_status() containsString:@"404"] && !placed() && !loads);

        model_url = [base stringByAppendingString:@"/altered"];
        model_download_start(); finish();
        ck("an altered file is refused", [model_download_status() containsString:@"modifié"] && !placed() && !loads);

        model_url = [base stringByAppendingString:@"/slow"];
        model_download_start(); spin(.3); model_download_cancel(); spin(.3);
        ck("a cancelled download leaves nothing", !model_downloading() && !model_download_status() && !placed() && !loads);

        model_url = [base stringByAppendingString:@"/cut"];
        model_download_start(); finish();
        ck("a cut is reported", [model_download_status() containsString:@"coupé"] && !placed() && !loads);
        bool rest = download_rest != nil;
        model_download_start(); finish();
        ck("the next try goes on from the cut", rest && !model_download_status() && placed().length == 3000000 && loads == 1);

        [@"broken" writeToFile:data_path(@"model.gguf") atomically:YES encoding:4 error:nil];
        model_url = [base stringByAppendingString:@"/good"];
        model_download_start(); model_download_start(); finish();
        ck("a good file replaces a broken one, once, and is loaded", !model_download_status() && placed().length == 3000000 && loads == 2);
        ck("no leftover", [NSFileManager.defaultManager contentsOfDirectoryAtPath:dir error:nil].count == 1);
        printf("%d failed\n", failed);
        return failed > 0;
    }
}
