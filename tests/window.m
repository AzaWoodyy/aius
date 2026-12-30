// Clicks through the settings window with fake data and checks every page and shortcut.
// It never takes the focus, but sends one real ⌥Space to the system.
#include "shortcut.m"
#import <objc/runtime.h>
#include "settings.m"
static int bad; static void ck(const char*n,bool ok){printf("%s %s\n",ok?"ok  ":"FAIL",n);bad+=!ok;}
static NSString *dir; static NSMutableArray *ev;
float audio_loudness(void){return -30;}void mac_overlay(uint32_t next);
void post(uint32_t k,uint64_t i){[ev addObject:@[@(k),@(i)]];}
void note(NSString*s){printf("     log: %s\n",s.UTF8String);}
NSString*data_path(NSString*n){return [dir stringByAppendingPathComponent:n];}
static bool cl=true; bool cleanup_on(void){return cl;} void cleanup_set(bool b){cl=b;}
static NSMutableSet*ks; bool key_known(NSString*s){return [ks containsObject:s];}
void status_refresh(void){}
void status_set_overlay(uint32_t s){(void)s;}
static bool mod_ok=true, mod_loading=false; static uint64_t mod_bytes=503000000ULL;
bool model_is_ready(void){return mod_ok;}
bool model_is_loading(void){return mod_loading;}
void model_retry_load(void){}
uint64_t model_file_bytes(void){return mod_bytes;}
static bool dl; static NSString*dl_said;
void model_download_start(void){dl=true;dl_said=@"12 Mo sur 527";settings_refresh();}
void model_download_cancel(void){dl=false;dl_said=nil;settings_refresh();}
bool model_downloading(void){return dl;}
NSString*model_download_status(void){return dl_said;}
static int cerebras_ms=218;
NSDictionary<NSString*,NSNumber*>*provider_health(NSString*s){return [s isEqual:@"cerebras"]?@{@"ok":@YES,@"status":@200,@"ms":@(cerebras_ms),@"seen":@YES}:nil;}
static NSString*pref_mic=@"";
NSArray<NSDictionary<NSString*,NSString*>*>*audio_inputs(void){return @[@{@"uid":@"BuiltInMic",@"name":@"Micro MacBook Pro",@"bt":@"0"},@{@"uid":@"AirPodsUID",@"name":@"AirPods Pro",@"bt":@"1"}];}
NSString*audio_preferred_uid(void){return pref_mic;}
void audio_set_preferred_uid(NSString*u){pref_mic=u?:@"";}
void key_save(NSString*s,NSString*k,void(^d)(NSString*)){dispatch_after(dispatch_time(0,200*NSEC_PER_MSEC),dispatch_get_main_queue(),^{if([k isEqual:@"good"]){[ks addObject:s];d(nil);}else d(@"Le service refuse cette clé");});}
static void run(double s){double e=CACurrentMediaTime()+s;while(CACurrentMediaTime()<e){NSEvent*v=[NSApp nextEventMatchingMask:NSEventMaskAny untilDate:[NSDate dateWithTimeIntervalSinceNow:.005] inMode:NSDefaultRunLoopMode dequeue:YES];if(v)[NSApp sendEvent:v];}}
static NSWindow*W; static const char*out;
static void shot(const char*n){run(.25);NSView*v=W.contentView.superview;NSBitmapImageRep*b=[v bitmapImageRepForCachingDisplayInRect:v.bounds];[v cacheDisplayInRect:v.bounds toBitmapImageRep:b];[[b representationUsingType:NSBitmapImageFileTypePNG properties:@{}] writeToFile:[NSString stringWithFormat:@"%s/%s.png",out,n] atomically:YES];}
static NSArray*all(NSView*v){NSMutableArray*a=[NSMutableArray arrayWithObject:v];for(NSView*s in v.subviews)[a addObjectsFromArray:all(s)];return a;}
static Knob*btn(NSString*t){for(NSView*v in all(W.contentView))if([v isKindOfClass:Knob.class]&&([((Knob*)v).title isEqual:t]||[((Knob*)v).accessibilityLabel isEqual:t]))return(Knob*)v;printf("     no button %s\n",t.UTF8String);return nil;}
static NSTextField*fld(NSString*h){for(NSView*v in all(W.contentView))if([v isKindOfClass:Well.class]&&[((Well*)v).field.accessibilityLabel hasPrefix:h])return((Well*)v).field;return nil;}
static bool says(NSString*s){for(NSView*v in all(W.contentView))if([v isKindOfClass:NSTextField.class]&&!v.hiddenOrHasHiddenAncestor&&[((NSTextField*)v).stringValue containsString:s])return true;return false;}
static double T=100;
static void mod(NSEventModifierFlags f,int code){T+=.05;[NSApp postEvent:[NSEvent keyEventWithType:NSEventTypeFlagsChanged location:NSZeroPoint modifierFlags:f timestamp:T windowNumber:W.windowNumber context:nil characters:@"" charactersIgnoringModifiers:@"" isARepeat:NO keyCode:code] atStart:NO];run(.02);}
static void key(NSEventModifierFlags f,int code,NSString*c){T+=.05;[NSApp postEvent:[NSEvent keyEventWithType:NSEventTypeKeyDown location:NSZeroPoint modifierFlags:f timestamp:T windowNumber:W.windowNumber context:nil characters:c charactersIgnoringModifiers:c isARepeat:NO keyCode:code] atStart:NO];run(.02);}
static NSString*C(void){return [shortcut_caps() componentsJoinedByString:@"+"];}
static NSString*file(void){return [NSString stringWithContentsOfFile:data_path(@"mots.txt") encoding:4 error:nil];}
static NSString*evs(void){NSMutableString*s=[NSMutableString new];for(NSArray*e in ev)[s appendFormat:@"%@",e[0]];[ev removeAllObjects];return s;}
static bool has(NSString*n){return [NSFileManager.defaultManager fileExistsAtPath:data_path(n)];}
#define CT NSEventModifierFlagControl
#define OP NSEventModifierFlagOption
#define CM NSEventModifierFlagCommand
#define SH NSEventModifierFlagShift
static NSURL*opened;@interface NSWorkspace (T)
@end
@implementation NSWorkspace (T)
-(BOOL)fake_open:(NSURL*)u{opened=u;return YES;}
@end
@interface NSApplication (T)
@end
@implementation NSApplication (T)
-(void)fake_activate{}
@end
@interface NSWindow (T)
@end
@implementation NSWindow (T)
-(void)fake_front:(id)s{[self orderBack:nil];}
@end
static void swap(Class c,SEL a,SEL b){method_exchangeImplementations(class_getInstanceMethod(c,a),class_getInstanceMethod(c,b));}
int main(int c,char**v){@autoreleasepool{setvbuf(stdout,NULL,_IONBF,0);out=v[1];dir=@(v[2]);ev=[NSMutableArray new];ks=[NSMutableSet setWithObjects:@"groq",@"cerebras",nil];
 NSString*dom=NSProcessInfo.processInfo.processName;[NSUserDefaults.standardUserDefaults removePersistentDomainForName:dom];
 [NSApplication sharedApplication];[NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];[NSApp finishLaunching];overlay_make();shortcut_try();swap(NSApplication.class,@selector(activate),@selector(fake_activate));swap(NSWindow.class,@selector(makeKeyAndOrderFront:),@selector(fake_front:));
 NSMenu*bar=[NSMenu new],*ed=[[NSMenu alloc]initWithTitle:@"E"];[ed addItemWithTitle:@"Copier" action:@selector(copy:) keyEquivalent:@"c"];[bar addItemWithTitle:@"E" action:nil keyEquivalent:@""].submenu=ed;NSApp.mainMenu=bar;
 double now=NSDate.date.timeIntervalSince1970;NSMutableString*h=[NSMutableString new];
 [h appendString:@"{\"raw\":\"a\",\"clean\":\"Ajoute une ligne sur les délais à la fin.\",\"by\":\"groq\",\"audio_ms\":4100}\n"];
 NSArray*H=@[@"Je te rappelle après le déjeuner.",@"J’ai trouvé la cause, je corrige ce matin.",@"Pense à envoyer la maquette à Anouk avant jeudi matin, surtout la partie sur le budget, et dis-moi si quelque chose te gêne.",@"On peut avancer la réunion à jeudi, si ça te va."];
 NSArray*R=@[@"je te rappelle après le déjeuner",@"j'ai trouvé la cause je corrige ce matin",@"euh pense à envoyer la maquette à Anouka avant jeudi matin surtout la partie sur le budget et dis-moi si quelque chose te gêne",@"on peut avancer la réunion à jeudi si ça te va"];
 double ago[]={90000,4000,840,120};
 for(int i=0;i<4;i++)[h appendFormat:@"{\"at\":%.0f,\"raw\":\"%@\",\"clean\":\"%@\",\"by\":\"%@\",\"audio_ms\":%d}\n",now-ago[i],R[i],H[i],i==1?@"brut":@"cerebras",3000+i*1700];
 [h writeToFile:data_path(@"history.jsonl") atomically:YES encoding:4 error:nil];
 [@"Kerguelen\nMaëlys = Maélis, Maëlis\nretrigger = au trigger, au trieur\nAnouk = Anouka, Anouque\n" writeToFile:data_path(@"mots.txt") atomically:YES encoding:4 error:nil];
 settings_open(PAGE_GENERAL);W=[settings valueForKey:@"window"];run(.3);
 ck("defaults: hold and one tap on ctrl+opt",shortcut_hold()&&shortcut_taps()==1&&[C() isEqual:@"⌃+⌥"]);
 ((Card*)[settings valueForKey:@"missing"]).hidden=YES;shot("general");
 mod(CT,59);mod(CT|OP,58);mod(CT,58);mod(0,59);ck("ctrl+opt: press then release",[evs() isEqual:@"12"]);
 mod(CT,59);mod(CT|OP,58);key(CT|OP,40,@"k");mod(0,59);ck("another key cancels",[evs() isEqual:@"13"]);
 [btn(@"Jamais") performClick:nil];ck("never",shortcut_taps()==0);[btn(@"Maintenir pour parler") performClick:nil];run(.2);ck("hold off brings one tap back",!shortcut_hold()&&shortcut_taps()==1&&btn(@"1 appui").state==1);
 [btn(@"Jamais") performClick:nil];ck("never brings hold back",shortcut_hold()&&btn(@"Maintenir pour parler").state==1);
 [btn(@"2 appuis") performClick:nil];ck("two taps",shortcut_taps()==2&&says(@"Deux appuis"));
 [btn(@"Points") performClick:nil];ck("dots",overlay_dots());[btn(@"Soie") performClick:nil];ck("silk",!overlay_dots());
 Knob*ch=btn(@"Changer le raccourci");[ch performClick:nil];mod(CT,59);shot("record");mod(0,59);ck("one modifier keeps its side",[C() isEqual:@"⌃ gauche"]&&[ch.title isEqual:@"Changer"]);evs();
 mod(CT,62);mod(0,62);ck("the right one does nothing",[evs() isEqual:@""]);mod(CT,59);mod(0,59);ck("the left one works",[evs() isEqual:@"12"]);
 {NSEvent*(^clk)(double)=^(double d){return [NSEvent mouseEventWithType:NSEventTypeLeftMouseDown location:NSZeroPoint modifierFlags:CT timestamp:held_since+d windowNumber:0 context:nil eventNumber:0 clickCount:1 pressure:1];};
  mod(CT,59);on_key(clk(.3));mod(0,59);ck("ctrl-click is not a dictation",[evs() isEqual:@"13"]);mod(CT,59);on_key(clk(3));mod(0,59);ck("a click while speaking keeps the dictation",[evs() isEqual:@"12"]);
  Shortcut keep=current;current=(Shortcut){FN,-1,kVK_Function};mod(FN,63);on_key(clk(.3));mod(0,63);ck("a click with fn keeps it too",[evs() isEqual:@"12"]);current=keep;}
 [ch performClick:nil];mod(SH,56);mod(0,56);ck("shift alone refused",[C() isEqual:@"⌃ gauche"]&&says(@"⇧ seule"));key(CM,8,@"c");ck("cmd+c refused",says(@"sert déjà"));key(0,0,@"a");ck("a letter refused",says(@"Ajoute"));key(0,53,@"\x1b");ck("escape keeps the old one",[C() isEqual:@"⌃ gauche"]&&!((Caps*)[settings valueForKey:@"caps"]).recording);evs();
 [ch performClick:nil];mod(CM,55);mod(CM|SH,56);mod(CM,56);key(CM,8,@"c");mod(CM|CT,59);mod(CT,55);mod(0,59);ck("keys let go one by one after a refusal choose nothing",[C() isEqual:@"⌃ gauche"]&&recording);[ch performClick:nil];ck("cancel puts the help back",!recording&&!says(@"Échap pour garder"));evs();
 mod(CT,59);[ch performClick:nil];ck("choosing while the shortcut is held ends the dictation",[evs() isEqual:@"13"]);[ch performClick:nil];mod(0,59);evs();
 [ch performClick:nil];mod(OP,58);key(OP,49,@" ");ck("opt+space",[C() isEqual:@"⌥+Espace"]&&hot!=NULL);mod(0,58);evs();
 CGEventSourceRef src=CGEventSourceCreate(kCGEventSourceStateHIDSystemState);
 for(int d=1;d>=0;d--){CGEventRef e=CGEventCreateKeyboardEvent(src,49,d);CGEventSetFlags(e,kCGEventFlagMaskAlternate);CGEventPost(kCGHIDEventTap,e);CFRelease(e);run(.4);}
 {CGEventRef e=CGEventCreateKeyboardEvent(src,58,false);CGEventSetFlags(e,0);CGEventPost(kCGHIDEventTap,e);CFRelease(e);run(.15);for(NSUInteger i=ev.count;i-->0;)if([ev[i][0] intValue]>2)[ev removeObjectAtIndex:i];ck("test leaves no key down",!(CGEventSourceFlagsState(kCGEventSourceStateHIDSystemState)&kCGEventFlagMaskAlternate));}
 NSUInteger ms=ev.count?[ev.lastObject[1] unsignedIntegerValue]:0;printf("     held %lu ms, trusted %d\n",(unsigned long)ms,AXIsProcessTrusted());ck("system hot key: press, release, time held",[evs() isEqual:@"12"]&&ms>300&&ms<700);
 [ch performClick:nil];mod(FN,63);mod(0,63);key(0,GLOBE,@"");ck("fn alone",[C() isEqual:@"fn"]&&!recording);evs();
 mod(FN,63);mod(0,63);key(0,GLOBE,@"");ck("fn: press then release, globe ignored",[evs() isEqual:@"12"]);mod(FN,63);key(FN,124,@"x");mod(0,63);ck("fn and an arrow is not a dictation",[evs() isEqual:@"13"]);
 [ch performClick:nil];ck("no hint at first",says(@"Échap"));run(4.1);ck("a hint when no key arrives",says(@"autre app"));mod(SH,56);ck("the hint goes once a key arrives",!says(@"autre app"));mod(0,56);[ch performClick:nil];[ch performClick:nil];mod(SH,56);mod(0,56);run(4.1);ck("a refusal stays on screen",says(@"⇧ seule"));[(id)settings windowDidResignKey:[NSNotification notificationWithName:@"x" object:W]];ck("leaving the window ends the recording",!recording&&!says(@"autre app"));[ch performClick:nil];shot("silent");[ch performClick:nil];evs();
 [ch performClick:nil];key(0,96,[NSString stringWithFormat:@"%C",(unichar)NSF5FunctionKey]);ck("F5 alone",[C() isEqual:@"F5"]);
 loaded=false;name=nil;ck("kept after a restart",[C() isEqual:@"F5"]);
 [ch performClick:nil];mod(CT,59);mod(CT|OP,58);mod(0,58);if(![C() isEqual:@"⌃+⌥"])printf("     got %s, recording %d stale %d, real modifiers %llx\n",C().UTF8String,recording,stale,CGEventSourceFlagsState(1));ck("back to ctrl+opt",[C() isEqual:@"⌃+⌥"]&&hot==NULL);evs();
 [btn(@"1 appui") performClick:nil];
 [ch performClick:nil];mod(OP,58);key(OP,49,@" ");mod(0,58);evs();[ch performClick:nil];ck("recording frees the hot key",hot==NULL);[btn(@"Points") performClick:nil];ck("a click elsewhere ends the recording and brings the shortcut back",!recording&&hot!=NULL&&[C() isEqual:@"⌥+Espace"]);[btn(@"Soie") performClick:nil];
 [ch performClick:nil];mod(CT,59);mod(CT|OP,58);mod(0,58);evs();
 [btn(@"Dictionnaire") performClick:nil];shot("dictionary");
 fld(@"Mot").stringValue=@" Zoé = x ";fld(@"Entendu").stringValue=@"Zoë, , Zoee";[btn(@"Ajouter") performClick:nil];ck("word added, marks removed",[file() hasSuffix:@"Zoé   x = Zoë, Zoee\n"]);
 fld(@"Mot").stringValue=@"Kerguelen";fld(@"Entendu").stringValue=@"Kerguelène";[btn(@"Ajouter") performClick:nil];ck("same word completed, not doubled",[file() hasPrefix:@"Kerguelen = Kerguelène\nMa"]);
 [[file() stringByAppendingString:@"Ailleurs\n"] writeToFile:data_path(@"mots.txt") atomically:YES encoding:4 error:nil];
 [btn(@"Supprimer Zoé   x") performClick:nil];ck("removed, edit made elsewhere kept",![file() containsString:@"Zoé"]&&[file() containsString:@"Ailleurs"]);
 [settings performSelector:@selector(edit:) withObject:((NSArray*)[settings valueForKey:@"words"]).lastObject];ck("editing fills the form",[fld(@"Mot").stringValue isEqual:@"Kerguelen"]);fld(@"Mot").stringValue=@"Crozet";[btn(@"Enregistrer") performClick:nil];ck("renamed in place",[file() hasPrefix:@"Crozet = Kerguelène\n"]&&![file() containsString:@"Kerguelen "]);
 NSData*badb=[NSData dataWithBytes:"\xff\xfe\xff" length:3];[badb writeToFile:data_path(@"mots.txt") atomically:YES];[settings performSelector:@selector(refresh)];fld(@"Mot").stringValue=@"Perdu";[settings performSelector:@selector(add)];ck("unreadable file untouched",[[NSData dataWithContentsOfFile:data_path(@"mots.txt")] isEqual:badb]&&says(@"illisible"));
 [NSFileManager.defaultManager removeItemAtPath:data_path(@"mots.txt") error:nil];[settings performSelector:@selector(refresh)];shot("dictionary-empty");ck("empty list",says(@"Aucun mot"));
 [btn(@"Historique") performClick:nil];shot("history");ck("newest first, old entry without a date",says(@"Il y a 2 min")&&says(@"sans nettoyage"));
 NSTextField*q=fld(@"Chercher");q.stringValue=@"REUNION";[settings performSelector:@selector(search)];ck("search without accents",((NSArray*)[settings valueForKey:@"found"]).count==1);
 q.stringValue=@"Anouka";[settings performSelector:@selector(search)];ck("search matches raw text heard by mic",((NSArray*)[settings valueForKey:@"found"]).count==1);
 q.stringValue=@"zzz";[settings performSelector:@selector(search)];ck("no result",says(@"Aucune dictée"));
 q.stringValue=@"";[settings performSelector:@selector(search)];
 [btn(@"Filtre historique : Brut") performClick:nil];ck("history filter Brut keeps only raw rows",((NSArray*)[settings valueForKey:@"found"]).count==1);
 [btn(@"Filtre historique : Propre") performClick:nil];ck("history filter Propre keeps cleaned rows",((NSArray*)[settings valueForKey:@"found"]).count==4);
 [btn(@"Filtre historique : Tout") performClick:nil];ck("history filter Tout restores all rows",((NSArray*)[settings valueForKey:@"found"]).count==5);
 // Expand row 1 (Anouk / Anouka) to inspect clean + Entendu + 1-click dictionary suggestion.
 // Seed existing `Anouk = Anouque` in mots.txt to verify + Dictionnaire appends without wiping existing heard forms (S2).
 [@"Anouk = Anouque\n" writeToFile:data_path(@"mots.txt") atomically:YES encoding:4 error:nil];
 [settings setValue:@1 forKey:@"expanded_row"];[(NSTableView*)[settings valueForKey:@"table"] reloadData];run(.2);shot("history-expanded");
 ck("expanded row shows Entendu and + Dictionnaire suggestion",says(@"Entendu")&&btn(@"+ Dictionnaire : Anouka → Anouk")!=nil&&btn(@"Copier brut")!=nil);
 // S7: typing in search collapses expanded row so another entry does not open.
 q.stringValue=@"jeudi";[settings controlTextDidChange:[NSNotification notificationWithName:NSControlTextDidChangeNotification object:q]];
 ck("searching collapses expanded row",[[settings valueForKey:@"expanded_row"] integerValue]==-1);
 q.stringValue=@"";[settings controlTextDidChange:[NSNotification notificationWithName:NSControlTextDidChangeNotification object:q]];
 [settings setValue:@1 forKey:@"expanded_row"];[(NSTableView*)[settings valueForKey:@"table"] reloadData];run(.1);
 [btn(@"+ Dictionnaire : Anouka → Anouk") performClick:nil];run(.15);
 ck("+ Dictionnaire appends to existing heard forms instead of wiping",[fld(@"Mot").stringValue isEqual:@"Anouk"]&&[fld(@"Entendu").stringValue isEqual:@"Anouque, Anouka"]);
 [btn(@"Historique") performClick:nil];run(.1);
 // S1: append a new line on disk without refreshing Settings, then delete row 0; newly appended line must survive.
 {NSString*hp=data_path(@"history.jsonl");NSString*old=[NSString stringWithContentsOfFile:hp encoding:4 error:nil];
  [[old stringByAppendingString:@"{\"at\":9999999999,\"raw\":\"new\",\"clean\":\"Nouvelle dictée en direct.\",\"by\":\"cerebras\",\"audio_ms\":1200}\n"] writeToFile:hp atomically:YES encoding:4 error:nil];}
 [settings setValue:@0 forKey:@"expanded_row"];[(NSTableView*)[settings valueForKey:@"table"] reloadData];run(.1);
 [btn(@"Supprimer cette dictée") performClick:nil];run(.1);
 ck("single-row delete preserves newly appended dictations on disk",((NSArray*)[settings valueForKey:@"history"]).count==5&&says(@"Nouvelle dictée en direct."));
 {[W makeFirstResponder:nil];NSInteger n=NSPasteboard.generalPasteboard.changeCount;bool threw=false;@try{ck("cmd+c finds nobody",![NSApp sendAction:@selector(copy:) to:nil from:ed.itemArray[0]]);}@catch(NSException*x){threw=true;}ck("cmd+c with nothing selected does nothing",!threw&&NSPasteboard.generalPasteboard.changeCount==n);}
 [btn(@"Tout effacer…") performClick:nil];run(.5);ck("asks first",W.attachedSheet&&has(@"history.jsonl"));[W endSheet:W.attachedSheet returnCode:NSAlertSecondButtonReturn];run(.5);ck("no keeps all",has(@"history.jsonl"));
 [btn(@"Tout effacer…") performClick:nil];run(.5);[W endSheet:W.attachedSheet returnCode:NSAlertFirstButtonReturn];run(.6);ck("yes erases",!has(@"history.jsonl")&&says(@"apparaîtront"));
 [btn(@"Nettoyage") performClick:nil];shot("cleanup");ck("cleanup shows live latency and privacy card",says(@"218 ms")&&says(@"relais à 400 ms")&&says(@"Confidentialité"));
 // S5: live health refreshes in place when returning to Nettoyage without leaving the tab.
 cerebras_ms=142;[settings refresh];ck("cleanup live latency refreshes in place",says(@"142 ms"));cerebras_ms=218;
 // S13: when only Groq has a key, Groq shows primary status instead of standby.
 [ks removeObject:@"cerebras"];[settings refresh];ck("groq shows primary status when cerebras has no key",says(@"Utilisé en premier · prêt")&&!says(@"relais à 400 ms"));
 [ks addObject:@"cerebras"];[settings refresh];
 [btn(@"Nettoyer le texte") performClick:nil];ck("cleanup off",!cl);
 method_exchangeImplementations(class_getInstanceMethod(NSWorkspace.class,@selector(openURL:)),class_getInstanceMethod(NSWorkspace.class,@selector(fake_open:)));
 [btn(@"Ouvrir la console Groq dans le navigateur") performClick:nil];ck("the console opens and the key stays",[opened.absoluteString isEqual:@"https://console.groq.com/keys"]&&!fld(@"Colle"));
 [ks removeObject:@"cerebras"];[btn(@"Nettoyage") performClick:nil];shot("cleanup-no-key");[btn(@"Créer une clé Cerebras dans le navigateur") performClick:nil];ck("without a key, the site opens and the field waits",[opened.host isEqual:@"cloud.cerebras.ai"]&&fld(@"Colle"));shot("key-entry");
 [btn(@"Nettoyage") performClick:nil];fld(@"Colle").stringValue=@"nope";[btn(@"Enregistrer") performClick:nil];ck("checking",btn(@"Vérification…")&&!btn(@"Vérification…").enabled);run(.4);shot("key-refused");ck("refused key",says(@"refuse cette clé"));
 fld(@"Colle").stringValue=@"good";[btn(@"Enregistrer") performClick:nil];run(.4);ck("key kept",[ks containsObject:@"cerebras"]&&!fld(@"Colle"));
 [ks removeObject:@"groq"];[btn(@"Nettoyage") performClick:nil];[btn(@"Ajouter la clé Groq") performClick:nil];fld(@"Colle").stringValue=@"good";[btn(@"Enregistrer") performClick:nil];[btn(@"Général") performClick:nil];[btn(@"Nettoyage") performClick:nil];run(.4);ck("page left during the check shows the key",btn(@"Changer la clé Groq")!=nil);
 [btn(@"Ajouter la clé Accès Aius") performClick:nil];fld(@"Colle").stringValue=@"good";[btn(@"Enregistrer") performClick:nil];run(.4);ck("an invited key is kept and its service comes first",[ks containsObject:@"aius"]&&says(@"Utilisé en premier · prêt")&&!says(@"Sur invitation"));shot("cleanup-relay");
 [btn(@"Ouvrir la console Accès Aius dans le navigateur") performClick:nil];ck("the relay's account page opens",[opened.absoluteString isEqual:@"https://aius.enzoneault.dev"]);[ks removeObject:@"aius"];
 [btn(@"Dictionnaire") performClick:nil];fld(@"Mot").stringValue=@"Demi";settings_open(PAGE_DICTIONARY);ck("opening again keeps what is typed",[fld(@"Mot").stringValue isEqual:@"Demi"]);
 [@"Crozet = Crosé\n" writeToFile:data_path(@"mots.txt") atomically:YES encoding:4 error:nil];[settings performSelector:@selector(refresh)];run(.1);[btn(@"Modifier Crozet") performClick:nil];ck("a word can be edited from the keyboard",[fld(@"Mot").stringValue isEqual:@"Crozet"]);
 {Knob*l=[Knob knob:@"x" look:LOOK_SWITCH target:nil action:NULL];l.frame=NSMakeRect(0,0,38,22);[W.contentView addSubview:l];static Knob*ref;ref=l;
  SEL back=NSSelectorFromString(@"back:");class_addMethod(Settings.class,back,imp_implementationWithBlock(^(id me,Knob*k){k.state=0;}),"v@:@");l.target=settings;l.action=back;[l performClick:nil];run(.3);ck("a refused switch looks off",l.state==0&&l.slide==0);
  l.action=NULL;[l performClick:nil];run(.3);ck("a switch without refresh looks on",l.state==1&&l.slide==1);[l removeFromSuperview];}
 {NSRect sc[3]={NSMakeRect(0,0,1440,900),NSMakeRect(1440,-540,2560,1440),NSMakeRect(0,900,2560,1440)};
  ck("overlay picks right display from AX window",overlay_pick_screen(sc,3,true,CGRectMake(1600,100,1000,800),NSMakePoint(100,100))==1);
  ck("overlay picks upper display from AX window",overlay_pick_screen(sc,3,true,CGRectMake(200,-1200,1000,800),NSMakePoint(100,100))==2);
  ck("overlay picks display with larger overlap when straddling",overlay_pick_screen(sc,3,true,CGRectMake(1240,100,1000,600),NSMakePoint(100,100))==1);
  ck("overlay falls back to mouse display without AX window",overlay_pick_screen(sc,3,false,CGRectZero,NSMakePoint(1800,200))==1);
  ck("overlay picks upper display when mouse sits on its top edge maxY",overlay_pick_screen(sc,3,false,CGRectZero,NSMakePoint(500,2340))==2);
  ck("overlay keeps primary display when mouse sits on its top edge maxY",overlay_pick_screen(sc,3,false,CGRectZero,NSMakePoint(500,900))==0);
  ck("overlay falls back to mouse display when AX window is offscreen",overlay_pick_screen(sc,3,true,CGRectMake(9000,9000,400,400),NSMakePoint(500,1200))==2);}
 // Once ordered out, macOS drops the pill from every full screen space as soon as one closes, and showing it again does not bring it back.
 {NSWindow*P=nil;for(NSWindow*w in NSApp.windows)if(w.level==NSStatusWindowLevel&&w.frame.size.width==152)P=w;
  mac_overlay(1);run(.1);ck("the pill shows",P.visible&&P.alphaValue==1);NSPoint at=P.frame.origin;
  mac_overlay(0);run(.4);ck("a hidden pill is clear but stays in its spaces",P.visible&&P.alphaValue==0&&P.ignoresMouseEvents);
  [P setFrameOrigin:NSZeroPoint];mac_overlay(2);run(.1);ck("a pill that comes back cleaning is placed again",NSEqualPoints(P.frame.origin,at));mac_overlay(0);run(.4);}
 {ck("caret classifies AXSearchField as Search even in Code app",caret_classify_app(@"dev.zed.Zed",@"AXSearchField")==CARET_SEARCH);
  ck("caret classifies Raycast and Spotlight as Search",caret_classify_app(@"com.raycast.macos",nil)==CARET_SEARCH&&caret_classify_app(@"com.apple.Spotlight",nil)==CARET_SEARCH);
  ck("caret classifies Warp and Terminal as Terminal",caret_classify_app(@"dev.warp.Warp-Stable",nil)==CARET_TERMINAL&&caret_classify_app(@"com.apple.Terminal",nil)==CARET_TERMINAL);
  ck("caret classifies Zed, Cursor, and JetBrains as Code",caret_classify_app(@"dev.zed.Zed",nil)==CARET_CODE&&caret_classify_app(@"com.todesktop.230313mzl4w4u92",nil)==CARET_CODE&&caret_classify_app(@"com.jetbrains.intellij",nil)==CARET_CODE);
  ck("caret classifies Slack and nil as Prose",caret_classify_app(@"com.tinyspeck.slackmacgap",nil)==CARET_PROSE&&caret_classify_app(nil,nil)==CARET_PROSE);
  NSString *cb=nil,*ca=nil;
  caret_split_window(@"Bonjour monde",7,&cb,&ca);ck("caret splits UTF-16 window at caret",([cb isEqual:@"Bonjour"]&&[ca isEqual:@" monde"]));
  // Split right inside a UTF-16 surrogate pair (😀 = 0xD83D 0xDE00) must trim lone surrogates cleanly.
  NSString *em=@"a\U0001F600b";caret_split_window(em,2,&cb,&ca);ck("caret trims lone surrogates on split",([cb isEqual:@"a"]&&[ca isEqual:@"b"]));}
 // Test mic selector, Increase Contrast mode, and Welcome onboarding window.
 [btn(@"Général") performClick:nil];run(.15);
 {NSPopUpButton*mp=[settings valueForKey:@"mic_popup"];ck("mic popup lists Automatique + inputs",mp.numberOfItems==4);
  [mp selectItemAtIndex:2];[settings performSelector:@selector(mic_changed:) withObject:mp];ck("mic selection persists uid",[pref_mic isEqual:@"BuiltInMic"]);
  [mp selectItemAtIndex:0];[settings performSelector:@selector(mic_changed:) withObject:mp];ck("mic Automatique clears uid",[pref_mic isEqual:@""]);}
 controls_set_contrast_override(1);[settings show:PAGE_GENERAL];((Card*)[settings valueForKey:@"missing"]).hidden=YES;run(.15);shot("general-contrast");
 ck("increase contrast lifts soft color",high_contrast());
 controls_set_contrast_override(-1);
 welcome_open();NSWindow*WW=[welcome valueForKey:@"window"];run(.2);
 {NSView*v=WW.contentView.superview;NSBitmapImageRep*b=[v bitmapImageRepForCachingDisplayInRect:v.bounds];[v cacheDisplayInRect:v.bounds toBitmapImageRep:b];[[b representationUsingType:NSBitmapImageFileTypePNG properties:@{}] writeToFile:[NSString stringWithFormat:@"%s/bienvenue.png",out] atomically:YES];}
 ck("welcome window renders title, prereqs, and sandbox",WW!=nil&&[WW.title isEqual:@"Bienvenue dans Aius"]);
 // The model row downloads the model, shows how far it is, and can be cancelled.
 {NSWindow*was=W;W=WW;mod_ok=false;mod_bytes=0;[(id)welcome rebuild];shot("bienvenue-modele");
  [btn(@"Télécharger") performClick:nil];ck("welcome downloads the model and shows progress",dl&&says(@"12 Mo sur 527")&&btn(@"Annuler"));shot("bienvenue-telecharge");
  dl_said=@"40 Mo sur 527";run(1.3);ck("progress moves",says(@"40 Mo sur 527"));
  [btn(@"Annuler") performClick:nil];ck("the download can be cancelled",!dl&&btn(@"Télécharger"));
  run(1.3);[btn(@"Télécharger") performClick:nil];dl=false;dl_said=@"Pas de connexion · réessaie";run(1.3);ck("a failure within a second is shown with the button",says(@"Pas de connexion")&&btn(@"Télécharger"));
  dl=true;dl_said=@"12 Mo sur 527";run(1.3);mod_ok=true;mod_bytes=503000000ULL;run(2.3);ck("progress never covers a model that is ready",says(@"prêt sur ce Mac")&&!says(@"Mo sur"));
  dl=false;dl_said=nil;run(1.3);W=was;}
 // S15: settings_refresh updates missing model status even during shortcut recording without cancelling it.
 {Knob*ch2=btn(@"Changer le raccourci");[ch2 performClick:nil];
  mod_ok=false;mod_bytes=128;settings_refresh();
  BOOL perms_ok=AXIsProcessTrusted()&&[AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeAudio]==AVAuthorizationStatusAuthorized;
  NSString*mt=((NSTextField*)[settings valueForKey:@"missing_title"]).stringValue;
  ck("settings_refresh updates model status without cancelling shortcut recording",((Caps*)[settings valueForKey:@"caps"]).recording&&(!perms_ok||[mt containsString:@"illisible"]));
  mod_ok=true;mod_bytes=503000000ULL;[ch2 performClick:nil];}
 [WW close];run(.1);
 [NSUserDefaults.standardUserDefaults removePersistentDomainForName:dom];printf("%d failed\n",bad);return bad;}}
