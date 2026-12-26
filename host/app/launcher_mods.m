// Mod 管理（原生，不依赖 CoreCLR）：扫 game/Data 与 game/Mods 的 About/About.xml，读写 Config/ModsConfig.xml，
// RimSort 式自动排序。为什么是原生：非 JIT 启动没有竞技场，进程里没有 CoreCLR；引擎等待态下游戏的 Mod 页
// 还没装载，而 ModsConfig.xml 只是文件——启动器读得写得，引擎装载时才读它。
// 排序算法与 mobile/ModSort.cs 同源（那边是游戏内「自动排序」按钮的前缀）：改一边要改另一边。
// ModsConfig.xml 在 Application.persistentDataPath = Documents/AppData/LocalLow/<公司>/<产品>/Config，
// setup 把它改道到 game/ 之外（换版保留）；公司/产品名不写死，走两层目录找。
#import "launcher_internal.h"
#include <string.h>
#include <math.h>

// ---- 小 DOM：NSXMLParser 建树。元素名不分大小写（mod 作者手写的标签随它）。----

@interface P17XmlElement : NSObject
@property (copy, nonatomic) NSString *name;
@property (strong, nonatomic) NSMutableString *text;
@property (strong, nonatomic) NSMutableArray<P17XmlElement *> *children;
- (NSArray<P17XmlElement *> *)all:(NSString *)name;
- (P17XmlElement *)one:(NSString *)name;
- (NSString *)value:(NSString *)name;
- (NSArray<NSString *> *)list:(NSString *)name;
- (NSArray<NSString *> *)liTexts;
// 版本化列表（<loadAfterByVersion><v1.5><li>…</li></v1.5>…）：有当前版本用当前，否则用低于当前的最高版本。
- (NSArray<P17XmlElement *> *)versioned:(NSString *)name current:(NSString *)current fallback:(NSString *)fallback;
@end

@implementation P17XmlElement
- (instancetype)init
{
    if ((self = [super init])) {
        _name = @"";
        _text = [NSMutableString string];
        _children = [NSMutableArray array];
    }
    return self;
}
- (NSArray<P17XmlElement *> *)all:(NSString *)name
{
    NSMutableArray<P17XmlElement *> *found = [NSMutableArray array];
    for (P17XmlElement *c in _children)
        if ([c.name caseInsensitiveCompare:name] == NSOrderedSame)
            [found addObject:c];
    return found;
}
- (P17XmlElement *)one:(NSString *)name
{
    for (P17XmlElement *c in _children)
        if ([c.name caseInsensitiveCompare:name] == NSOrderedSame)
            return c;
    return nil;
}
- (NSString *)value:(NSString *)name
{
    P17XmlElement *c = [self one:name];
    return c ? [c.text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet] : nil;
}
- (NSArray<NSString *> *)liTexts
{
    NSMutableArray<NSString *> *values = [NSMutableArray array];
    for (P17XmlElement *li in [self all:@"li"]) {
        NSString *v = [li.text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (v.length)
            [values addObject:v];
    }
    return values;
}
- (NSArray<NSString *> *)list:(NSString *)name
{
    NSMutableArray<NSString *> *values = [NSMutableArray array];
    for (P17XmlElement *holder in [self all:name])
        [values addObjectsFromArray:[holder liTexts]];
    return values;
}
- (NSArray<P17XmlElement *> *)versioned:(NSString *)name current:(NSString *)current fallback:(NSString *)fallback
{
    P17XmlElement *holder = [self one:name];
    if (!holder)
        return nil;
    NSArray<NSString *> *wanted = fallback ? @[current, fallback] : @[current];
    for (NSString *want in wanted) {
        for (P17XmlElement *c in holder.children) {
            NSString *key = [c.name lowercaseString];
            if ([key hasPrefix:@"v"] && key.length > 1)
                key = [key substringFromIndex:1];
            if ([key isEqualToString:want])
                return [c all:@"li"];
        }
    }
    return nil;
}
@end

@interface P17XmlBuilder : NSObject <NSXMLParserDelegate>
@property (strong, nonatomic) P17XmlElement *root;
@end

@implementation P17XmlBuilder
{
    NSMutableArray<P17XmlElement *> *_stack;
}
- (instancetype)init
{
    if ((self = [super init]))
        _stack = [NSMutableArray array];
    return self;
}
- (void)parser:(NSXMLParser *)parser didStartElement:(NSString *)elementName namespaceURI:(NSString *)namespaceURI
    qualifiedName:(NSString *)qualifiedName attributes:(NSDictionary<NSString *, NSString *> *)attributeDict
{
    (void)parser; (void)namespaceURI; (void)qualifiedName; (void)attributeDict;
    P17XmlElement *e = [P17XmlElement new];
    e.name = elementName;
    if (_stack.count == 0) {
        if (_root == nil)
            _root = e;
    } else {
        [_stack.lastObject.children addObject:e];
    }
    [_stack addObject:e];
}
- (void)parser:(NSXMLParser *)parser foundCharacters:(NSString *)string
{
    (void)parser;
    [_stack.lastObject.text appendString:string];
}
- (void)parser:(NSXMLParser *)parser foundCDATA:(NSData *)CDATABlock
{
    (void)parser;
    NSString *s = [[NSString alloc] initWithData:CDATABlock encoding:NSUTF8StringEncoding];
    if (s)
        [_stack.lastObject.text appendString:s];
}
- (void)parser:(NSXMLParser *)parser didEndElement:(NSString *)elementName namespaceURI:(NSString *)namespaceURI
    qualifiedName:(NSString *)qualifiedName
{
    (void)parser; (void)elementName; (void)namespaceURI; (void)qualifiedName;
    if (_stack.count)
        [_stack removeLastObject];
}
@end

static P17XmlElement *P17XmlLoad(NSString *path)
{
    NSXMLParser *parser = [[NSXMLParser alloc] initWithContentsOfURL:[NSURL fileURLWithPath:path]];
    if (!parser)
        return nil;
    P17XmlBuilder *builder = [P17XmlBuilder new];
    parser.delegate = builder;
    [parser parse];
    return builder.root;
}

// 目录里不分大小写找一个条目（游戏找 About / About.xml 就是这样找的）。
static NSString *P17Resolve(NSString *dir, NSString *name)
{
    NSString *direct = [dir stringByAppendingPathComponent:name];
    if ([NSFileManager.defaultManager fileExistsAtPath:direct])
        return direct;
    NSString *lower = name.lowercaseString;
    for (NSString *entry in [NSFileManager.defaultManager contentsOfDirectoryAtPath:dir error:nil]) {
        if ([entry.lowercaseString isEqualToString:lower]) {
            NSString *found = [dir stringByAppendingPathComponent:entry];
            if ([NSFileManager.defaultManager fileExistsAtPath:found])
                return found;
        }
    }
    return nil;
}

// 文件第一行的数字（.workshop 的 id、PublishedFileId.txt）；没有回 0。
static unsigned long long P17FirstNumber(NSString *path)
{
    NSString *all = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil];
    if (!all)
        return 0;
    NSString *first = [all componentsSeparatedByString:@"\n"].firstObject ?: @"";
    unsigned long long n = [[first stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet] longLongValue];
    return n > 0 ? n : 0;
}

static NSArray<NSString *> *P17SortedDirs(NSString *dir)
{
    NSMutableArray<NSString *> *names = [NSMutableArray array];
    for (NSString *entry in [NSFileManager.defaultManager contentsOfDirectoryAtPath:dir error:nil]) {
        if ([NSFileManager.defaultManager fileExistsAtPath:[dir stringByAppendingPathComponent:entry] isDirectory:NULL])
            [names addObject:entry];
    }
    [names sortUsingSelector:@selector(localizedCaseInsensitiveCompare:)];
    return names;
}

static BOOL P17Number(NSString *s)
{
    if (s.length == 0)
        return NO;
    for (NSUInteger i = 0; i < s.length; i++)
        if ([s characterAtIndex:i] < '0' || [s characterAtIndex:i] > '9')
            return NO;
    return YES;
}

// ---- mod 模型 ----

@interface P17Mod : NSObject
@property (copy, nonatomic) NSString *packageId;       // About.xml 里写的
@property (copy, nonatomic) NSString *name;
@property (copy, nonatomic) NSString *author;
@property (copy, nonatomic) NSString *modVersion;
@property (copy, nonatomic) NSString *folder;
@property (copy, nonatomic) NSArray<NSString *> *supported;
@property (copy, nonatomic) NSArray<NSString *> *after, *before, *forceAfter, *forceBefore, *incompatible, *dependencies;
@property (nonatomic) BOOL official;        // 在 Data/ 里
@property (nonatomic) BOOL broken;          // About.xml 读不出，或没有 packageId
@property (nonatomic) BOOL duplicate;       // 同一个 packageId 已经有更靠前的目录（游戏只认第一个）
@property (nonatomic) unsigned long long workshop;
@property (readonly, nonatomic) NSString *plain;
@property (readonly, nonatomic) NSString *displayName;
@property (readonly, nonatomic) BOOL compatible;
@end

static NSString *P17Plain(NSString *id)
{
    NSString *s = [id stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet].lowercaseString;
    if ([s hasSuffix:@"_steam"])
        s = [s substringToIndex:s.length - 6];
    return s;
}

static NSString *P17OfficialName(NSString *plain)
{
    static NSDictionary<NSString *, NSString *> *names;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        names = @{@"ludeon.rimworld": P17L(@"RimWorld 核心", @"RimWorld Core"),
                  @"ludeon.rimworld.royalty": P17L(@"皇权（Royalty）", @"Royalty"),
                  @"ludeon.rimworld.ideology": P17L(@"文化（Ideology）", @"Ideology"),
                  @"ludeon.rimworld.biotech": P17L(@"生物科技（Biotech）", @"Biotech"),
                  @"ludeon.rimworld.anomaly": P17L(@"异象（Anomaly）", @"Anomaly"),
                  @"ludeon.rimworld.odyssey": P17L(@"奥德赛（Odyssey）", @"Odyssey")};
    });
    return names[plain] ?: plain;
}

// 当前游戏的 major.minor（Version.txt 第一行 "1.7.5041 rev1065" → "1.7"）；读不出按 1.7。
static NSString *P17CurrentVersion(void)
{
    NSString *line = port17_game_version_line();
    NSString *number = [line componentsSeparatedByString:@" "].firstObject ?: @"";
    NSArray<NSString *> *parts = [number componentsSeparatedByString:@"."];
    if (parts.count >= 2 && P17Number(parts[0]) && P17Number(parts[1]))
        return [NSString stringWithFormat:@"%@.%@", parts[0], parts[1]];
    return @"1.7";
}

// "1.5" / "1.5.4104" → (major, minor)；读不出回 NO。
static BOOL P17VersionParts(NSString *v, long *major, long *minor)
{
    NSArray<NSString *> *parts = [v componentsSeparatedByString:@"."];
    if (parts.count < 2 || !P17Number(parts[0]) || !P17Number(parts[1]))
        return NO;
    *major = parts[0].integerValue;
    *minor = parts[1].integerValue;
    return YES;
}

@implementation P17Mod
- (instancetype)init
{
    if ((self = [super init])) {
        _packageId = @"";
        _name = @"";
        _author = @"";
        _modVersion = @"";
        _folder = @"";
        _supported = @[];
        _after = @[]; _before = @[]; _forceAfter = @[]; _forceBefore = @[]; _incompatible = @[]; _dependencies = @[];
    }
    return self;
}
- (NSString *)plain
{
    return P17Plain(_packageId);
}
- (NSString *)displayName
{
    if (_name.length)
        return _name;
    if (_official)
        return P17OfficialName(self.plain);
    return _packageId.length ? _packageId : _folder.lastPathComponent;
}
- (BOOL)compatible
{
    long cm = 1, cn = 7;
    if (!P17VersionParts(P17CurrentVersion(), &cm, &cn))
        return YES;
    for (NSString *v in _supported) {
        long m = 0, n = 0;
        if (P17VersionParts(v, &m, &n) && m == cm && n == cn)
            return YES;
    }
    return NO;
}
@end

static P17Mod *P17ModFromFolder(NSString *folder, BOOL official, NSString *current)
{
    P17Mod *m = [P17Mod new];
    m.folder = folder;
    m.official = official;
    NSString *about = P17Resolve(folder, @"About");
    NSString *file = about ? P17Resolve(about, @"About.xml") : nil;
    P17XmlElement *root = file ? P17XmlLoad(file) : nil;
    P17XmlElement *meta = [root one:@"ModMetaData"] ?: root;
    if (!meta) {
        m.broken = YES;
        return m;
    }
    m.packageId = [meta value:@"packageId"] ?: @"";
    if (m.packageId.length == 0) {
        m.broken = YES;
        return m;
    }
    m.name = [meta value:@"name"] ?: @"";
    m.author = [meta value:@"author"] ?: @"";
    m.modVersion = [meta value:@"modVersion"] ?: @"";
    m.supported = [meta list:@"supportedVersions"];

    // 当前 major.minor 与「低于当前的最高支持版本」（mod 为旧版本写的规则回退到它）
    long cm = 1, cn = 7;
    P17VersionParts(current, &cm, &cn);
    NSString *fallback = nil;
    long bm = -1, bn = -1;
    for (NSString *v in m.supported) {
        long a = 0, b = 0;
        if (!P17VersionParts(v, &a, &b))
            continue;
        if ((a < cm || (a == cm && b < cn)) && (a > bm || (a == bm && b > bn))) {
            bm = a; bn = b;
            fallback = [NSString stringWithFormat:@"%ld.%ld", a, b];
        }
    }
    NSMutableArray<NSString *> *after = [[meta list:@"loadAfter"] mutableCopy];
    NSMutableArray<NSString *> *before = [[meta list:@"loadBefore"] mutableCopy];
    NSMutableArray<NSString *> *incompatible = [[meta list:@"incompatibleWith"] mutableCopy];
    NSMutableArray<NSString *> *dependencies = [NSMutableArray array];
    for (P17XmlElement *li in [meta all:@"modDependencies"]) {
        for (P17XmlElement *dep in [li all:@"li"]) {
            NSString *id = [dep value:@"packageId"];
            if (id.length)
                [dependencies addObject:id];
        }
    }
    NSArray<P17XmlElement *> *versioned = [meta versioned:@"loadAfterByVersion" current:current fallback:fallback];
    if (versioned) {
        after = [NSMutableArray array];
        for (P17XmlElement *li in versioned)
            [after addObject:li.text];
    }
    versioned = [meta versioned:@"loadBeforeByVersion" current:current fallback:fallback];
    if (versioned) {
        before = [NSMutableArray array];
        for (P17XmlElement *li in versioned)
            [before addObject:li.text];
    }
    versioned = [meta versioned:@"incompatibleWithByVersion" current:current fallback:fallback];
    if (versioned) {
        incompatible = [NSMutableArray array];
        for (P17XmlElement *li in versioned)
            [incompatible addObject:li.text];
    }
    versioned = [meta versioned:@"modDependenciesByVersion" current:current fallback:fallback];
    if (versioned) {
        dependencies = [NSMutableArray array];
        for (P17XmlElement *li in versioned) {
            NSString *id = [li value:@"packageId"];
            if (id.length)
                [dependencies addObject:id];
        }
    }
    m.after = after;
    m.before = before;
    m.incompatible = incompatible;
    m.dependencies = dependencies;
    m.forceAfter = [meta list:@"forceLoadAfter"];
    m.forceBefore = [meta list:@"forceLoadBefore"];

    // 工坊来历：.workshop 的第一行，或 About/PublishedFileId.txt，或目录名就是 id
    m.workshop = P17FirstNumber([folder stringByAppendingPathComponent:@".workshop"]);
    if (m.workshop == 0 && about)
        m.workshop = P17FirstNumber([about stringByAppendingPathComponent:@"PublishedFileId.txt"]);
    if (m.workshop == 0) {
        NSString *n = folder.lastPathComponent;
        if (n.length >= 6 && P17Number(n))
            m.workshop = n.longLongValue;
    }
    return m;
}

// ---- 社区规则库（RimSort 的 ModRules.txt：随包一份，游戏里下载更新的那份在 Config/，谁的表头时间新用谁）----

@interface P17Rule : NSObject
@property (strong, nonatomic) NSMutableArray<NSString *> *after, *before, *incompatible;
@property (nonatomic) BOOL top, bottom;
@end
@implementation P17Rule
- (instancetype)init
{
    if ((self = [super init])) {
        _after = [NSMutableArray array];
        _before = [NSMutableArray array];
        _incompatible = [NSMutableArray array];
    }
    return self;
}
@end

static long P17RulesTimestamp(NSString *path)
{
    if (![NSFileManager.defaultManager fileExistsAtPath:path])
        return -1;
    NSString *all = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil];
    NSString *first = [all componentsSeparatedByString:@"\n"].firstObject ?: @"";
    if (![first hasPrefix:@"# rules "])
        return 0;
    NSArray<NSString *> *words = [first componentsSeparatedByString:@" "];
    if (words.count >= 3 && P17Number(words[2]))
        return words[2].longLongValue;
    return 0;
}

static NSDictionary<NSString *, P17Rule *> *P17RulesLoad(NSString *configDir, NSString **dateOut)
{
    NSString *shipped = [[NSBundle mainBundle] pathForResource:@"ModRules" ofType:@"txt"];
    NSString *downloaded = configDir ? [configDir stringByAppendingPathComponent:@"ModRules.txt"] : nil;
    NSString *chosen = nil;
    long best = -1;
    for (NSString *path in @[shipped ?: @"", downloaded ?: @""]) {
        long ts = P17RulesTimestamp(path);
        if (ts > best) {
            best = ts;
            chosen = path;
        }
    }
    if (dateOut) {
        if (chosen == nil || best <= 0)
            *dateOut = P17L(@"无", @"none");
        else
            *dateOut = [NSDateFormatter localizedStringFromDate:[NSDate dateWithTimeIntervalSince1970:(NSTimeInterval)best]
                                                      dateStyle:NSDateFormatterShortStyle timeStyle:NSDateFormatterNoStyle];
    }
    NSMutableDictionary<NSString *, P17Rule *> *rules = [NSMutableDictionary dictionary];
    if (!chosen)
        return rules;
    NSString *all = [NSString stringWithContentsOfFile:chosen encoding:NSUTF8StringEncoding error:nil] ?: @"";
    for (NSString *line in [all componentsSeparatedByString:@"\n"]) {
        if (line.length == 0 || [line hasPrefix:@"#"])
            continue;
        NSArray<NSString *> *parts = [line componentsSeparatedByString:@"\t"];
        P17Rule *rule = [P17Rule new];
        for (NSUInteger i = 1; i < parts.count; i++) {
            NSString *part = parts[i];
            if ([part hasPrefix:@"after="]) {
                for (NSString *id in [[part substringFromIndex:6] componentsSeparatedByString:@","])
                    if (id.length) [rule.after addObject:id];
            } else if ([part hasPrefix:@"before="]) {
                for (NSString *id in [[part substringFromIndex:7] componentsSeparatedByString:@","])
                    if (id.length) [rule.before addObject:id];
            } else if ([part hasPrefix:@"incompatible="]) {
                for (NSString *id in [[part substringFromIndex:13] componentsSeparatedByString:@","])
                    if (id.length) [rule.incompatible addObject:id];
            } else if ([part isEqualToString:@"top"]) {
                rule.top = YES;
            } else if ([part isEqualToString:@"bottom"]) {
                rule.bottom = YES;
            }
        }
        rules[P17Plain(parts[0])] = rule;
    }
    return rules;
}


// ---- 自动排序（与 mobile/ModSort.cs 的 Sort 同源）----

typedef NSInteger P17SortSource;
static const P17SortSource P17SortSourceMod = 0;
static const P17SortSource P17SortSourceDependency = 1;
static const P17SortSource P17SortSourceCommunity = 2;
static const P17SortSource P17SortSourceBuiltIn = 3;

static NSString *P17SortSourceLabel(P17SortSource source)
{
    switch (source) {
        case P17SortSourceDependency: return P17L(@"依赖", @"Dependency");
        case P17SortSourceCommunity: return P17L(@"社区规则库", @"Community rules");
        case P17SortSourceBuiltIn: return P17L(@"内置", @"Built in");
        default: return P17L(@"mod 自带", @"Mod's About.xml");
    }
}

@class P17SortEntry;

@interface P17SortEdge : NSObject
@property (strong, nonatomic) P17SortEntry *other;
@property (nonatomic) P17SortSource source;      // 默认 = mod 自带的 About.xml
@end
@implementation P17SortEdge
@end

@interface P17SortEntry : NSObject
@property (strong, nonatomic) P17Mod *mod;
@property (nonatomic) NSUInteger index;
@property (copy, nonatomic) NSString *plain;
@property (nonatomic) NSInteger tier;
@property (strong, nonatomic) NSMutableArray<P17SortEdge *> *after, *before;
@property (nonatomic) BOOL done, marked;
@property (nonatomic) NSInteger position;    // 排序后的位置
@end
@implementation P17SortEntry
- (instancetype)init
{
    if ((self = [super init])) {
        _tier = 2;
        _after = [NSMutableArray array];
        _before = [NSMutableArray array];
    }
    return self;
}
@end

static void P17Link(P17SortEntry *first, P17SortEntry *second, P17SortSource source, NSInteger *counts)
{
    if (!first || !second || first == second)
        return;
    for (P17SortEdge *e in second.after)
        if (e.other == first)
            return;
    P17SortEdge *a = [P17SortEdge new];
    a.other = first;
    a.source = source;
    [second.after addObject:a];
    P17SortEdge *b = [P17SortEdge new];
    b.other = second;
    b.source = source;
    [first.before addObject:b];
    if (source == P17SortSourceMod) counts[0]++;
    else if (source == P17SortSourceDependency) counts[1]++;
    else if (source == P17SortSourceCommunity) counts[2]++;
    else counts[3]++;
}

static void P17Closure(NSArray<P17SortEntry *> *start, BOOL backwards)
{
    NSMutableArray<P17SortEntry *> *queue = [start mutableCopy];
    for (P17SortEntry *e in start)
        e.marked = YES;
    while (queue.count) {
        P17SortEntry *e = queue.firstObject;
        [queue removeObjectAtIndex:0];
        NSArray<P17SortEdge *> *edges = backwards ? e.before : e.after;
        for (P17SortEdge *edge in edges) {
            if (!edge.other.marked) {
                edge.other.marked = YES;
                [queue addObject:edge.other];
            }
        }
    }
}

// ---- 仓库：扫出来的 mod + ModsConfig.xml 的启用列表 ----

@interface P17ModStore : NSObject
@property (class, nonatomic, readonly) P17ModStore *shared;
@property (copy, nonatomic) NSString *gameDir;
@property (copy, nonatomic) NSString *configPath;       // Config/ModsConfig.xml（不在 nil）
@property (copy, nonatomic) NSString *configDir;        // 它所在的目录
@property (copy, nonatomic) NSString *versionLine;      // Version.txt 第一行，写进 <version>
@property (strong, nonatomic) NSMutableArray<P17Mod *> *mods;      // 官方在前（Data/ 的字母序），Mods/ 在后
@property (strong, nonatomic) NSMutableArray<P17Mod *> *broken;    // 读不出 / 没有 packageId / 重复的目录
@property (strong, nonatomic) NSMutableArray<NSString *> *nested;  // 套在子目录里的 mod（游戏不认）
@property (strong, nonatomic) NSMutableArray<NSString *> *active;
@property (strong, nonatomic) NSMutableArray<NSString *> *knownExpansions;
@property (nonatomic) BOOL configLoaded;
@property (nonatomic) NSInteger generation;             // 工坊往 Mods/ 装了东西就加一
@property (atomic, assign) BOOL sortRunning;            // autoSort 在后台线程读规则和启用列表
- (void)reload;
- (void)ensureFresh;
- (P17Mod *)modForId:(NSString *)packageId;
- (NSArray<P17Mod *> *)activeMods;     // 有目录的启用 mod，按加载顺序
- (NSArray<NSString *> *)missing;      // 启用了却没有目录的 id（官方内容不算）
- (NSString *)save;                    // 写 ModsConfig.xml；出错回原因，成功 nil
- (NSString *)autoSort:(NSArray<P17Mod *> **)orderOut;
- (void)setMod:(P17Mod *)mod active:(BOOL)on;
- (void)reorderActive:(NSArray<P17Mod *> *)order;
- (void)removeId:(NSString *)plain;
- (void)resetDefault;
@end

@implementation P17ModStore
{
    NSString *_freshKey;
}

+ (P17ModStore *)shared
{
    static P17ModStore *shared;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        shared = [P17ModStore new];
    });
    return shared;
}

- (instancetype)init
{
    if ((self = [super init])) {
        _mods = [NSMutableArray array];
        _broken = [NSMutableArray array];
        _nested = [NSMutableArray array];
        _active = [NSMutableArray array];
        _knownExpansions = [NSMutableArray array];
        _generation = 0;
    }
    return self;
}

- (NSString *)freshKey
{
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *game = port17_game_dir();
    NSString *config = port17_mods_config_path();
    NSDate * (^mtime)(NSString *) = ^NSDate *(NSString *path) {
        return [[fm attributesOfItemAtPath:path error:nil] fileModificationDate];
    };
    return [NSString stringWithFormat:@"%ld|%@|%@|%@|%@", (long)_generation,
            mtime([game stringByAppendingPathComponent:@"Mods"]) ?: @"", mtime(config) ?: @"",
            game ?: @"", config ?: @""];
}

// 启动页的卡片每行日志都刷：只在 Mods/ 或 ModsConfig.xml 动过、工坊装过东西时才重扫
- (void)ensureFresh
{
    NSString *key = self.freshKey;
    if ([key isEqualToString:_freshKey])
        return;
    [self reload];
}

- (void)reload
{
    self.gameDir = port17_game_dir();
    self.configPath = port17_mods_config_path();
    self.configDir = self.configPath.stringByDeletingLastPathComponent;
    self.versionLine = port17_game_version_line() ?: @"";
    NSMutableArray<P17Mod *> *mods = [NSMutableArray array];
    NSMutableArray<P17Mod *> *broken = [NSMutableArray array];
    NSMutableArray<NSString *> *nested = [NSMutableArray array];
    NSString *current = P17CurrentVersion();
    if (self.gameDir) {
        // 官方：Data/*（游戏自己的扫描就是这一层）
        NSString *data = [self.gameDir stringByAppendingPathComponent:@"Data"];
        for (NSString *sub in P17SortedDirs(data)) {
            P17Mod *m = P17ModFromFolder([data stringByAppendingPathComponent:sub], YES, current);
            if (m.broken)
                [broken addObject:m];
            else
                [mods addObject:m];
        }
        // Mods/*：游戏只认直接子目录里带 About/About.xml 的。没有的看是不是套了一层的容器
        //（整合包 / 工坊原样），是就记下来提醒，不是就当杂物不吭声。
        NSMutableDictionary<NSString *, P17Mod *> *seen = [NSMutableDictionary dictionary];
        for (P17Mod *m in mods)
            seen[m.plain] = m;
        NSString *modsDir = [self.gameDir stringByAppendingPathComponent:@"Mods"];
        for (NSString *sub in P17SortedDirs(modsDir)) {
            NSString *path = [modsDir stringByAppendingPathComponent:sub];
            P17Mod *m = P17ModFromFolder(path, NO, current);
            if (m.broken) {
                BOOL own = P17Resolve(path, @"About") != nil;
                if (own)
                    m.name = sub; // 报错时叫得出它是谁
                NSUInteger inner = 0;
                if (!own) {
                    for (NSString *name in P17SortedDirs(path))
                        if (P17Resolve([path stringByAppendingPathComponent:name], @"About"))
                            inner++;
                }
                if (!own && inner == 0)
                    continue; // 杂物目录：游戏不看，也不提
                if (!own) {
                    [nested addObject:[NSString stringWithFormat:P17L(@"%@（套了 %lu 个 mod）", @"%@ (wraps %lu mods)"), sub, (unsigned long)inner]];
                    continue;
                }
                [broken addObject:m];
                continue;
            }
            P17Mod *first = seen[m.plain];
            if (first) {
                m.duplicate = YES;
                [broken addObject:m];
                continue;
            }
            seen[m.plain] = m;
            [mods addObject:m];
        }
    }
    self.mods = mods;
    self.broken = broken;
    self.nested = nested;

    // ModsConfig.xml：activeMods（启用与顺序）、knownExpansions（见过的官方内容——没见过的，游戏会自己启用）
    NSMutableArray<NSString *> *active = [NSMutableArray array];
    NSMutableArray<NSString *> *known = [NSMutableArray array];
    self.configLoaded = NO;
    if (self.configPath) {
        P17XmlElement *root = P17XmlLoad(self.configPath);
        if (root) {
            self.configLoaded = YES;
            for (NSString *id in [root list:@"activeMods"]) {
                NSString *plain = P17Plain(id);
                if (plain.length && ![active containsObject:plain])
                    [active addObject:plain];
            }
            for (NSString *id in [root list:@"knownExpansions"])
                if (id.length && ![known containsObject:id.lowercaseString])
                    [known addObject:id.lowercaseString];
        }
    }
    if (!self.configLoaded) {
        // 没有配置 = 游戏第一次运行前的样子：核心 + 全部兼容的官方内容（游戏 Reset() 的内容）
        [active addObject:@"ludeon.rimworld"];
        for (P17Mod *m in mods)
            if (m.official && ![m.plain isEqualToString:@"ludeon.rimworld"] && m.compatible && ![active containsObject:m.plain])
                [active addObject:m.plain];
    }
    self.active = active;
    self.knownExpansions = known;
    _freshKey = self.freshKey;
}

- (P17Mod *)modForId:(NSString *)packageId
{
    NSString *plain = P17Plain(packageId ?: @"");
    for (P17Mod *m in _mods)
        if ([m.plain isEqualToString:plain])
            return m;
    return nil;
}

- (NSArray<P17Mod *> *)activeMods
{
    NSMutableArray<P17Mod *> *out = [NSMutableArray array];
    for (NSString *id in _active) {
        P17Mod *m = [self modForId:id];
        if (m)
            [out addObject:m];
    }
    return out;
}

- (NSArray<NSString *> *)missing
{
    NSMutableArray<NSString *> *out = [NSMutableArray array];
    for (NSString *id in _active)
        if (![self modForId:id] && ![id hasPrefix:@"ludeon."])
            [out addObject:id];
    return out;
}

- (NSString *)save
{
    if (!self.configDir)
        return P17L(@"Config 目录不在（先进一次游戏）", @"The Config folder is missing (launch the game once first)");
    NSFileManager *fm = NSFileManager.defaultManager;
    // 留底：第一次改之前存一份原件，以后每次存上一版
    if (self.configLoaded && self.configPath) {
        NSString *orig = [self.configPath stringByAppendingPathExtension:@"orig"];
        if (![fm fileExistsAtPath:orig])
            [fm copyItemAtPath:self.configPath toPath:orig error:nil];
        NSString *bak = [self.configPath stringByAppendingPathExtension:@"bak"];
        if ([fm fileExistsAtPath:bak])
            [fm removeItemAtPath:bak error:nil];
        [fm copyItemAtPath:self.configPath toPath:bak error:nil];
    }
    // Preserve the user's load order exactly. Core is still required, but Harmony and rules marked
    // "before Core" may legitimately sit above it, so the writer must not force it to position 1.
    NSMutableArray<NSString *> *active = [NSMutableArray array];
    BOOL hasCore = NO;
    for (NSString *id in _active)
        if (![active containsObject:id]) {
            [active addObject:id];
            if ([id isEqualToString:@"ludeon.rimworld"])
                hasCore = YES;
        }
    if (!hasCore)
        [active addObject:@"ludeon.rimworld"];
    // 见过的官方内容：文件里的 + 这次扫到的（没记的，游戏启动时会自己启用）
    NSMutableArray<NSString *> *known = [_knownExpansions mutableCopy];
    for (P17Mod *m in _mods)
        if (m.official && ![m.plain isEqualToString:@"ludeon.rimworld"] && ![known containsObject:m.plain])
            [known addObject:m.plain];

    NSString *version = self.versionLine.length ? self.versionLine : P17CurrentVersion();
    NSMutableString *xml = [NSMutableString stringWithString:@"<?xml version=\"1.0\" encoding=\"utf-8\"?>\n<ModsConfigData>\n"];
    [xml appendFormat:@"  <version>%@</version>\n  <activeMods>\n", version];
    for (NSString *id in active)
        [xml appendFormat:@"    <li>%@</li>\n", id];
    [xml appendString:@"  </activeMods>\n  <knownExpansions>\n"];
    for (NSString *id in known)
        [xml appendFormat:@"    <li>%@</li>\n", id];
    [xml appendString:@"  </knownExpansions>\n</ModsConfigData>\n"];

    if (![fm fileExistsAtPath:self.configDir])
        [fm createDirectoryAtPath:self.configDir withIntermediateDirectories:YES attributes:nil error:nil];
    NSError *error = nil;
    if (![xml writeToFile:self.configPath atomically:YES encoding:NSUTF8StringEncoding error:&error])
        return error.localizedDescription ?: P17L(@"写不进 ModsConfig.xml", @"Could not write ModsConfig.xml");
    _active = active;
    _knownExpansions = known;
    self.configLoaded = YES;
    boot_log([NSString stringWithFormat:@"Mod 管理：ModsConfig.xml 已写入（启用 %lu 个）", (unsigned long)active.count]);
    return nil;
}

- (void)setMod:(P17Mod *)mod active:(BOOL)on
{
    NSString *plain = mod.plain;
    NSMutableArray<NSString *> *active = [NSMutableArray array];
    for (NSString *id in _active)
        if (![id isEqualToString:plain])
            [active addObject:id];
    if (on)
        [active addObject:plain];
    _active = active;
}

- (void)removeId:(NSString *)plain
{
    NSMutableArray<NSString *> *active = [NSMutableArray array];
    for (NSString *id in _active)
        if (![id isEqualToString:plain])
            [active addObject:id];
    _active = active;
}

// 新的加载顺序：有目录的按 order 排，缺目录的留在原来的位置上。
- (void)reorderActive:(NSArray<P17Mod *> *)order
{
    NSMutableArray<NSString *> *out = [NSMutableArray array];
    NSUInteger k = 0;
    for (NSString *id in _active) {
        if ([self modForId:id]) {
            if (k < order.count)
                [out addObject:order[k++].plain];
        } else {
            [out addObject:id];
        }
    }
    if (out.count)
        _active = out;
}

- (void)resetDefault
{
    NSMutableArray<NSString *> *active = [NSMutableArray arrayWithObject:@"ludeon.rimworld"];
    for (P17Mod *m in _mods)
        if (m.official && ![m.plain isEqualToString:@"ludeon.rimworld"] && m.compatible)
            [active addObject:m.plain];
    _active = active;
}

- (NSString *)autoSort:(NSArray<P17Mod *> **)orderOut
{
    static NSArray<NSString *> *official, *first, *frameworks;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        official = @[@"ludeon.rimworld", @"ludeon.rimworld.royalty", @"ludeon.rimworld.ideology",
                     @"ludeon.rimworld.biotech", @"ludeon.rimworld.anomaly", @"ludeon.rimworld.odyssey"];
        first = @[@"brrainz.harmony", @"zetrith.prepatcher"];
        frameworks = @[@"unlimitedhugs.hugslib", @"oskarpotocki.vanillafactionsexpanded.core",
                       @"imranfish.xmlextensions", @"sindre0830.universum"];
    });
    NSArray<P17Mod *> *mods = self.activeMods;
    if (orderOut)
        *orderOut = @[];
    if (mods.count == 0)
        return P17L(@"没有启用的 mod。", @"No mods are enabled.");
    NSString *rulesDate = nil;
    NSDictionary<NSString *, P17Rule *> *rules = P17RulesLoad(self.configDir, &rulesDate);

    NSMutableArray<P17SortEntry *> *entries = [NSMutableArray array];
    NSMutableDictionary<NSString *, P17SortEntry *> *byId = [NSMutableDictionary dictionary];
    for (NSUInteger i = 0; i < mods.count; i++) {
        P17SortEntry *e = [P17SortEntry new];
        e.mod = mods[i];
        e.index = i;
        e.plain = mods[i].plain;
        [entries addObject:e];
        if (!byId[e.plain])
            byId[e.plain] = e;
    }
    P17SortEntry * (^find)(NSString *) = ^P17SortEntry *(NSString *packageId) {
        return byId[P17Plain(packageId ?: @"")];
    };
    NSInteger counts[4] = {0, 0, 0, 0};
    NSMutableArray<NSString *> *incompatible = [NSMutableArray array];
    for (P17SortEntry *e in entries) {
        P17Mod *m = e.mod;
        for (NSString *id in [m.after arrayByAddingObjectsFromArray:m.forceAfter])
            P17Link(find(id), e, P17SortSourceMod, counts);
        for (NSString *id in [m.before arrayByAddingObjectsFromArray:m.forceBefore])
            P17Link(e, find(id), P17SortSourceMod, counts);
        for (NSString *id in m.dependencies) {
            P17SortEntry *dep = find(id);
            BOOL contradicts = NO;
            for (P17SortEdge *edge in e.before)
                if (edge.other == dep)
                    contradicts = YES;
            if (dep && !contradicts)
                P17Link(dep, e, P17SortSourceDependency, counts);
        }
        P17Rule *r = rules[e.plain];
        if (r) {
            for (NSString *id in r.after)
                P17Link(find(id), e, P17SortSourceCommunity, counts);
            for (NSString *id in r.before)
                P17Link(e, find(id), P17SortSourceCommunity, counts);
            for (NSString *id in r.incompatible) {
                P17SortEntry *other = find(id);
                if (other)
                    [incompatible addObject:[NSString stringWithFormat:@"%@ 与 %@", m.displayName, other.mod.displayName]];
            }
        }
    }
    P17SortEntry *core = find(@"ludeon.rimworld");
    for (NSString *id in first)
        P17Link(find(id), core, P17SortSourceBuiltIn, counts);
    P17SortEntry *previous = core;
    for (NSUInteger i = 1; i < official.count; i++) {
        P17SortEntry *expansion = find(official[i]);
        if (expansion) {
            P17Link(previous, expansion, P17SortSourceBuiltIn, counts);
            previous = expansion;
        }
    }

    // 层：官方 + Harmony / Prepatcher 及其「之后」的闭包 → 0；框架与规则标 top 的及其闭包 → 1；标 bottom 的及其「之前」的闭包 → 3
    NSMutableArray<P17SortEntry *> *top = [NSMutableArray array];
    for (P17SortEntry *e in entries)
        if ([official containsObject:e.plain] || [first containsObject:e.plain])
            [top addObject:e];
    for (P17SortEntry *e in entries)
        e.marked = NO;
    P17Closure(top, NO);
    for (P17SortEntry *e in entries)
        if (e.marked)
            e.tier = 0;
    NSMutableArray<P17SortEntry *> *frameworkList = [NSMutableArray array];
    for (P17SortEntry *e in entries)
        if (e.tier == 2 && ([frameworks containsObject:e.plain] || rules[e.plain].top))
            [frameworkList addObject:e];
    for (P17SortEntry *e in entries)
        e.marked = NO;
    P17Closure(frameworkList, NO);
    for (P17SortEntry *e in entries)
        if (e.marked && e.tier == 2)
            e.tier = 1;
    NSMutableArray<P17SortEntry *> *bottom = [NSMutableArray array];
    for (P17SortEntry *e in entries)
        if (rules[e.plain].bottom)
            [bottom addObject:e];
    for (P17SortEntry *e in entries)
        e.marked = NO;
    P17Closure(bottom, YES);
    for (P17SortEntry *e in entries)
        if (e.marked && e.tier == 2)
            e.tier = 3;

    // 拓扑序：规则允许时按现在的先后取
    NSMutableArray<P17SortEntry *> *remaining = [entries sortedArrayUsingComparator:^NSComparisonResult(P17SortEntry *a, P17SortEntry *b) {
        if (a.tier != b.tier)
            return a.tier < b.tier ? NSOrderedAscending : NSOrderedDescending;
        return a.index < b.index ? NSOrderedAscending : NSOrderedDescending;
    }].mutableCopy;
    NSMutableArray<P17SortEntry *> *placed = [NSMutableArray array];
    NSMutableArray<NSString *> *conflicts = [NSMutableArray array];
    while (remaining.count) {
        P17SortEntry *pick = nil;
        for (P17SortEntry *e in remaining) {
            BOOL ready = YES;
            for (P17SortEdge *a in e.after)
                if (!a.other.done)
                    ready = NO;
            if (ready) {
                pick = e;
                break;
            }
        }
        if (!pick) {
            // 成环：排在前的那个留在原位，它没满足的规则报出来
            pick = remaining.firstObject;
            for (P17SortEdge *a in pick.after)
                if (!a.other.done)
                    [conflicts addObject:[NSString stringWithFormat:P17L(@"- %@ 要在 %@ 之后%@", @"- %@ must come after %@%@"),
                                          pick.mod.displayName, a.other.mod.displayName,
                                          a.source != P17SortSourceMod ? [NSString stringWithFormat:P17L(@"（%@）", @" (%@)"), P17SortSourceLabel(a.source)] : @""]];
        }
        [remaining removeObject:pick];
        pick.done = YES;
        [placed addObject:pick];
    }

    // 挪了位置的是哪些：最长保持原序的子序列之外的
    for (NSUInteger i = 0; i < placed.count; i++)
        placed[i].position = (NSInteger)i;
    NSUInteger n = entries.count;
    long *positions = calloc(n + 1, sizeof(long));
    long *length = calloc(n + 1, sizeof(long));
    long *prev = calloc(n + 1, sizeof(long));
    long bestEnd = -1;
    for (NSUInteger i = 0; i < n; i++) {
        positions[i] = (long)entries[i].position;
        length[i] = 1;
        prev[i] = -1;
        for (NSUInteger j = 0; j < i; j++) {
            if (positions[j] < positions[i] && length[j] + 1 > length[i]) {
                length[i] = length[j] + 1;
                prev[i] = (long)j;
            }
        }
        if (bestEnd < 0 || length[i] > length[bestEnd])
            bestEnd = (long)i;
    }
    NSMutableSet<P17SortEntry *> *kept = [NSMutableSet set];
    for (long i = bestEnd; i >= 0; i = prev[i])
        [kept addObject:entries[(NSUInteger)i]];
    free(positions);
    free(length);
    free(prev);

    NSMutableArray<NSString *> *moved = [NSMutableArray array];
    NSMutableArray<P17Mod *> *order = [NSMutableArray array];
    for (P17SortEntry *e in placed) {
        [order addObject:e.mod];
        if (![kept containsObject:e])
            [moved addObject:[NSString stringWithFormat:@"- %@  %lu → %ld", e.mod.displayName,
                              (unsigned long)(e.index + 1), (long)e.position + 1]];
    }
    NSMutableString *report = [NSMutableString stringWithFormat:
        P17L(@"共 %lu 个，调整了 %lu 个的位置。规则：mod 自带 %ld 条、依赖 %ld 条、社区规则库 %ld 条（库日期 %@）、内置 %ld 条。",
             @"%lu total; moved %lu positions. Rules: %ld from mods, %ld dependencies, %ld community database entries (database date %@), %ld built in."),
        (unsigned long)entries.count, (unsigned long)moved.count, (long)counts[0], (long)counts[1], (long)counts[2],
        rulesDate ?: P17L(@"无", @"none"), (long)counts[3]];
    if (moved.count == 0)
        [report appendString:P17L(@"\n\n现在的顺序已经符合全部规则。", @"\n\nThe current order already satisfies every rule.")];
    else
        [report appendFormat:P17L(@"\n\n调整：\n%@", @"\n\nMoves:\n%@"), [moved componentsJoinedByString:@"\n"]];
    if (conflicts.count) {
        NSMutableArray<NSString *> *lines = [NSMutableArray array];
        for (NSString *c in conflicts)                  // 去重但保持先后
            if (![lines containsObject:c])
                [lines addObject:c];
        [report appendFormat:P17L(@"\n\n互相矛盾、没有满足的规则（这些 mod 保持原来的先后）：\n%@",
                                  @"\n\nConflicting rules that were not satisfied (these mods keep their original order):\n%@"),
         [lines componentsJoinedByString:@"\n"]];
    }
    if (incompatible.count) {
        NSMutableArray<NSString *> *lines = [NSMutableArray array];
        for (NSString *c in incompatible)
            if (![lines containsObject:c])
                [lines addObject:[NSString stringWithFormat:@"- %@", c]];
        [report appendFormat:P17L(@"\n\n社区规则库标注为不兼容：\n%@", @"\n\nMarked incompatible by the community rules database:\n%@"),
         [lines componentsJoinedByString:@"\n"]];
    }
    // The caller applies the order on the main thread, after the rule walk has left the UI thread.
    if (orderOut)
        *orderOut = order;
    return report;
}

@end

// ---- 对外 ----

NSString *port17_mods_config_path(void)
{
    NSString *low = [NSHomeDirectory() stringByAppendingPathComponent:@"Documents/AppData/LocalLow"];
    NSFileManager *fm = NSFileManager.defaultManager;
    for (NSString *company in [fm contentsOfDirectoryAtPath:low error:nil]) {
        NSString *companyDir = [low stringByAppendingPathComponent:company];
        NSString *direct = [companyDir stringByAppendingPathComponent:@"Config/ModsConfig.xml"];
        if ([fm fileExistsAtPath:direct])
            return direct;
        for (NSString *product in [fm contentsOfDirectoryAtPath:companyDir error:nil]) {
            NSString *nested = [[companyDir stringByAppendingPathComponent:product] stringByAppendingPathComponent:@"Config/ModsConfig.xml"];
            if ([fm fileExistsAtPath:nested])
                return nested;
        }
    }
    return nil;
}

NSString *launcher_mods_summary(int *activeOut, int *inactiveOut, int *missingOut)
{
    P17ModStore *store = P17ModStore.shared;
    if (!store.sortRunning)
        [store ensureFresh];
    NSArray<P17Mod *> *on = [store activeMods];
    int missing = (int)store.missing.count;
    NSMutableSet<NSString *> *onSet = [NSMutableSet set];
    for (P17Mod *m in on)
        [onSet addObject:m.plain];
    int inactive = 0;
    for (P17Mod *m in store.mods)
        if (![onSet containsObject:m.plain])
            inactive++;
    if (activeOut)
        *activeOut = store.configLoaded ? (int)store.active.count : -1;
    if (inactiveOut)
        *inactiveOut = store.gameDir ? inactive : -1;
    if (missingOut)
        *missingOut = store.gameDir ? missing : -1;
    if (!store.gameDir)
        return P17L(@"游戏不在", @"Game not found");
    if (!store.configLoaded)
        return P17L(@"Config/ModsConfig.xml 不在（首次进游戏后生成）",
                    @"Config/ModsConfig.xml is missing (generated after first game launch)");
    NSString *text = [NSString stringWithFormat:P17L(@"已启用 %d · 未启用 %d", @"Enabled %d · disabled %d"),
                      (int)store.active.count, inactive];
    if (missing)
        text = [text stringByAppendingFormat:P17L(@" · 缺目录 %d", @" · missing folders %d"), missing];
    return text;
}

void launcher_mods_note_change(void)
{
    P17ModStore *store = P17ModStore.shared;
    store.generation++;
    dispatch_async(dispatch_get_main_queue(), ^{
        [NSNotificationCenter.defaultCenter postNotificationName:@"Port17ModsChanged" object:nil];
    });
}

// ---- 页面：已启用（可拖动排序）/ 未启用 / 启用了却没目录，外加读不出 About.xml 的目录与套在子目录里的提醒 ----

static const NSInteger P17SecOn = 0, P17SecOff = 1, P17SecMissing = 2, P17SecBad = 3, P17SecNested = 4;

@interface P17ModCell : UITableViewCell
@property (strong, nonatomic) UILabel *title;
@property (strong, nonatomic) UILabel *subtitle;
@property (strong, nonatomic) UISwitch *switcher;
@property (strong, nonatomic) NSLayoutConstraint *switchWidth;
@property (copy, nonatomic) void (^onToggle)(BOOL on);
@end

@implementation P17ModCell
- (instancetype)initWithStyle:(UITableViewCellStyle)style reuseIdentifier:(NSString *)reuseIdentifier
{
    if ((self = [super initWithStyle:UITableViewCellStyleDefault reuseIdentifier:reuseIdentifier])) {
        self.backgroundColor = UIColor.clearColor;
        _title = launcher_label(15, UIFontWeightSemibold, UIColor.labelColor);
        _title.numberOfLines = 2;
        _subtitle = launcher_label(12, UIFontWeightRegular, UIColor.secondaryLabelColor);
        _subtitle.numberOfLines = 4;
        _switcher = [UISwitch new];
        _switcher.onTintColor = port17_accent();
        _switcher.translatesAutoresizingMaskIntoConstraints = NO;
        [_switcher addTarget:self action:@selector(toggled) forControlEvents:UIControlEventValueChanged];
        UIView *content = self.contentView;
        [content addSubview:_title];
        [content addSubview:_subtitle];
        [content addSubview:_switcher];
        UILayoutGuide *margin = content.layoutMarginsGuide;
        _switchWidth = [_switcher.widthAnchor constraintEqualToConstant:51];
        [NSLayoutConstraint activateConstraints:@[
            [_title.topAnchor constraintEqualToAnchor:content.topAnchor constant:10],
            [_title.leadingAnchor constraintEqualToAnchor:margin.leadingAnchor],
            [_subtitle.topAnchor constraintEqualToAnchor:_title.bottomAnchor constant:2],
            [_subtitle.leadingAnchor constraintEqualToAnchor:margin.leadingAnchor],
            [_subtitle.bottomAnchor constraintEqualToAnchor:content.bottomAnchor constant:-10],
            [_switcher.leadingAnchor constraintEqualToAnchor:_subtitle.trailingAnchor constant:10],
            [_switcher.trailingAnchor constraintEqualToAnchor:margin.trailingAnchor],
            [_switcher.centerYAnchor constraintEqualToAnchor:content.centerYAnchor],
            _switchWidth,
        ]];
    }
    return self;
}
- (void)toggled
{
    if (self.onToggle)
        self.onToggle(self.switcher.on);
}
@end

@interface P17ModsPageVC : UITableViewController
@property (weak, nonatomic) LauncherVC *root;
@property (strong, nonatomic) NSArray<NSNumber *> *sections;
@property (strong, nonatomic) NSArray<P17Mod *> *on, *off, *bad;
@property (strong, nonatomic) NSArray<NSString *> *missing, *nested;
@property (nonatomic) BOOL sorting;              // 「调整顺序」中：拖动，不显示开关
@property (nonatomic) BOOL sortingBusy;          // 自动排序在后台跑：按钮停住，页面不重扫
@property (nonatomic) BOOL orderDirty;           // 拖动只改内存顺序；完成 / 离开页面时一次写盘
@property (strong, nonatomic) UIView *dragSnapshot;
@property (strong, nonatomic) NSIndexPath *dragSource;
@property (nonatomic) CGFloat dragOffset;
@property (strong, nonatomic) UILabel *headline, *detail;
@property (strong, nonatomic) UIButton *sortButton, *editButton, *resetButton;
- (void)refresh;
- (void)setSorting:(BOOL)on;
- (void)dragMods:(UILongPressGestureRecognizer *)gesture;
- (BOOL)moveActiveRowFrom:(NSIndexPath *)from to:(NSIndexPath *)to;
@end

static __weak P17ModsPageVC *g_mods_live = nil;

UIViewController *launcher_make_mods_page(LauncherVC *root)
{
    P17ModsPageVC *page = [[P17ModsPageVC alloc] initWithStyle:UITableViewStylePlain];
    page.root = root;
    return page;
}

static void P17Retitle(UIButton *button, NSString *title)
{
    UIButtonConfiguration *config = button.configuration;
    config.title = title;
    button.configuration = config;
}

static NSString *P17ModSubtitle(P17Mod *m, P17ModStore *store)
{
    NSMutableArray<NSString *> *parts = [NSMutableArray arrayWithObject:m.plain];
    if (m.author.length)
        [parts addObject:m.author];
    if (m.official)
        [parts addObject:P17L(@"官方", @"Official")];
    if (m.workshop)
        [parts addObject:[NSString stringWithFormat:P17L(@"工坊 %llu", @"Workshop %llu"), m.workshop]];
    if (!m.compatible)
        [parts addObject:[NSString stringWithFormat:P17L(@"不支持当前版本（只写了 %@）",
                          @"Not compatible with this game version (lists %@ only)"),
                          [m.supported componentsJoinedByString:@" / "]]];
    NSMutableArray<NSString *> *lacking = [NSMutableArray array];
    for (NSString *d in m.dependencies)
        if (![store modForId:d])
            [lacking addObject:P17Plain(d)];
    if (lacking.count)
        [parts addObject:[NSString stringWithFormat:P17L(@"缺依赖：%@", @"Missing dependency: %@"),
                          [lacking componentsJoinedByString:@", "]]];
    return [parts componentsJoinedByString:@" · "];
}

@implementation P17ModsPageVC

- (void)viewDidLoad
{
    [super viewDidLoad];
    self.tableView.backgroundColor = UIColor.clearColor;
    self.tableView.rowHeight = UITableViewAutomaticDimension;
    self.tableView.estimatedRowHeight = 58;
    [self.tableView registerClass:P17ModCell.class forCellReuseIdentifier:@"mod"];
    UILongPressGestureRecognizer *drag = [[UILongPressGestureRecognizer alloc]
        initWithTarget:self action:@selector(dragMods:)];
    drag.minimumPressDuration = 0.18;
    drag.allowableMovement = 24;
    [self.tableView addGestureRecognizer:drag];
    __weak P17ModsPageVC *ws = self;
    _sortButton = launcher_small_button(P17L(@"自动排序", @"Auto sort"), ^(UIButton *b) { [ws autoSortTapped:b]; });
    _editButton = launcher_small_button(P17L(@"调整顺序", @"Reorder"), ^(UIButton *b) { [ws setSorting:!ws.sorting]; });
    _resetButton = launcher_small_button(P17L(@"恢复默认", @"Reset default"), ^(UIButton *b) { [ws resetTapped:b]; });
    _headline = launcher_label(15, UIFontWeightSemibold, UIColor.labelColor);
    _headline.numberOfLines = 0;
    _detail = launcher_label(12, UIFontWeightRegular, UIColor.secondaryLabelColor);
    _detail.numberOfLines = 0;
    UILabel *hint = launcher_label(11, UIFontWeightRegular, UIColor.tertiaryLabelColor);
    hint.numberOfLines = 0;
    hint.text = P17L(@"长按已启用的 mod 行可以直接拖动排序，Harmony 可以放在核心前。「自动排序」按规则排：Harmony / Prepatcher 和标为 Core 前的 → 官方内容 → 框架 → 其它 → 标了置底的；"
                      "规则互相矛盾时保持原来的先后，并在报告里说明。",
                      @"Long-press an enabled mod row to drag it; Harmony may sit before Core. Auto sort follows RimSort's community rules database: Harmony / Prepatcher and anything marked before Core → official content → frameworks → everything else → bottom-marked mods; "
                      @"conflicting rules keep the current order and are explained in the report.");
    UIStackView *row = launcher_stack(@[_sortButton, _editButton, _resetButton], UILayoutConstraintAxisHorizontal, 8);
    row.distribution = UIStackViewDistributionFillEqually;
    UIStackView *col = launcher_stack(@[_headline, _detail, row, hint], UILayoutConstraintAxisVertical, 10);
    UIVisualEffectView *card = launcher_card(col);
    UIView *header = [UIView new];
    [header addSubview:card];
    [NSLayoutConstraint activateConstraints:@[
        [card.topAnchor constraintEqualToAnchor:header.topAnchor constant:8],
        [card.leadingAnchor constraintEqualToAnchor:header.leadingAnchor constant:20],
        [card.trailingAnchor constraintEqualToAnchor:header.trailingAnchor constant:-20],
        [card.bottomAnchor constraintEqualToAnchor:header.bottomAnchor constant:-8],
    ]];
    self.tableView.tableHeaderView = header;
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(modsChanged) name:@"Port17ModsChanged" object:nil];
    [self refresh];
}

- (void)dealloc
{
    [NSNotificationCenter.defaultCenter removeObserver:self];
}

- (void)viewWillAppear:(BOOL)animated
{
    [super viewWillAppear:animated];
    g_mods_live = self;
    [self refresh];
}

- (void)viewWillDisappear:(BOOL)animated
{
    [super viewWillDisappear:animated];
    if (self.dragSnapshot) {
        [self.dragSnapshot removeFromSuperview];
        self.dragSnapshot = nil;
        self.dragSource = nil;
        [self.tableView reloadData];
    }
    if (self.sortingBusy)
        return;
    if (self.sorting && self.orderDirty)
        [self setSorting:NO];
}

- (void)viewDidLayoutSubviews
{
    [super viewDidLayoutSubviews];
    [self sizeHeader];
}

// 表头随文字自适应高度（宽度跟表走）
- (void)sizeHeader
{
    UIView *header = self.tableView.tableHeaderView;
    if (!header)
        return;
    CGFloat width = self.tableView.bounds.size.width;
    if (fabs(header.frame.size.width - width) > 0.5)
        header.frame = CGRectMake(0, 0, width, header.frame.size.height);
    CGSize fit = [header systemLayoutSizeFittingSize:CGSizeMake(width, 0)
                          withHorizontalFittingPriority:UILayoutPriorityRequired
                                verticalFittingPriority:UILayoutPriorityFittingSizeLevel];
    if (fabs(header.frame.size.height - fit.height) > 0.5 || fabs(header.frame.size.width - width) > 0.5) {
        header.frame = CGRectMake(0, 0, width, fit.height);
        self.tableView.tableHeaderView = header;
    }
}

// 工坊往 Mods/ 装了东西（桥那边通知）：页在屏上且没在排序就重扫
- (void)modsChanged
{
    P17ModStore *store = P17ModStore.shared;
    if (self.view.window && !self.sorting && !self.sortingBusy && !store.sortRunning)
        [self refresh];
}

- (void)refresh
{
    P17ModStore *store = P17ModStore.shared;
    [store ensureFresh];
    self.on = [store activeMods];
    NSMutableSet<NSString *> *onSet = [NSMutableSet set];
    for (P17Mod *m in self.on)
        [onSet addObject:m.plain];
    NSMutableArray<P17Mod *> *off = [NSMutableArray array];
    for (P17Mod *m in store.mods)
        if (![onSet containsObject:m.plain])
            [off addObject:m];
    self.off = off;
    self.missing = [store missing];
    self.bad = store.broken;
    self.nested = store.nested;
    NSMutableArray<NSNumber *> *sections = [NSMutableArray arrayWithObject:@(P17SecOn)];
    if (off.count)
        [sections addObject:@(P17SecOff)];
    if (self.missing.count)
        [sections addObject:@(P17SecMissing)];
    if (self.bad.count)
        [sections addObject:@(P17SecBad)];
    if (self.nested.count)
        [sections addObject:@(P17SecNested)];
    self.sections = sections;

    BOOL can = store.gameDir != nil && store.configLoaded && !self.sortingBusy && !store.sortRunning;
    if (!store.gameDir) {
        self.headline.text = P17L(@"游戏不在", @"Game not found");
        self.detail.text = P17L(@"到「工具」页点「导入游戏资源」导入游戏包；mod 文件夹放进 Port17 的 Documents/game/Mods。",
                                @"Use Import game resources on the Tools tab to import a game package; put mod folders in Port17's Documents/game/Mods.");
    } else if (!store.configLoaded) {
        self.headline.text = [NSString stringWithFormat:P17L(@"找到 %lu 个 mod，还没进过游戏",
                              @"Found %lu mods; the game has not run yet"), (unsigned long)store.mods.count];
        self.detail.text = P17L(@"ModsConfig.xml 要进一次游戏（到主菜单）才生成，之后在这里开关和排序。",
                                @"ModsConfig.xml is generated after one game launch (to the main menu); then you can switch and sort mods here.");
    } else {
        self.headline.text = [NSString stringWithFormat:P17L(@"已启用 %lu · 未启用 %lu",
                              @"Enabled %lu · disabled %lu"),
                              (unsigned long)self.on.count, (unsigned long)off.count];
        self.detail.text = self.sortingBusy
            ? P17L(@"正在按规则排序……完成后再弹报告。", @"Sorting by the rules… the report opens when it finishes.")
            : self.sorting
            ? P17L(@"按住一行拖动调整加载顺序（从上到下依次加载），松手自动保存；完事点「完成」。",
                   @"Hold a row and drag to set load order (loaded top to bottom); it saves when you release. Tap Done when finished.")
            : P17L(@"从上到下依次加载。点一行看详情；向左滑可以把 Mods/ 里的 mod 移到废纸篓。",
                   @"Mods load from top to bottom. Tap a row for details; swipe left to move a Mods/ mod to Trash.");
    }
    self.sortButton.enabled = can;
    self.editButton.enabled = can && self.on.count > 1 && !self.sortingBusy;
    self.resetButton.enabled = can;
    if (!can && self.sorting)
        [self setSorting:NO];
    [self.tableView reloadData];
    [self sizeHeader];
}

// 写盘；失败就把原因说出来，内存里的列表不动
- (NSString *)persist
{
    NSString *error = [P17ModStore.shared save];
    if (error)
        launcher_alert(self, P17L(@"没保存上", @"Could not save"),
                       [NSString stringWithFormat:P17L(@"%@\n\nMod 列表没有改动生效。", @"%@\n\nThe mod list changes did not take effect."), error]);
    launcher_home_refresh();
    [self refresh];
    return error;
}

- (void)setSorting:(BOOL)on
{
    if (self.sortingBusy)
        return;
    if (!on && self.orderDirty) {
        self.orderDirty = NO;
        P17ModStore *store = P17ModStore.shared;
        [store ensureFresh];
        [store reorderActive:self.on];
        NSString *error = [store save];
        _sorting = NO;
        P17Retitle(self.editButton, P17L(@"调整顺序", @"Reorder"));
        launcher_home_refresh();
        [self refresh];
        if (error)
            launcher_alert(self, P17L(@"没保存上", @"Could not save"),
                           [NSString stringWithFormat:P17L(@"%@\n\nMod 列表没有改动生效。", @"%@\n\nThe mod list changes did not take effect."), error]);
        return;
    }
    // This method overrides the sorting property's setter. Writing through self here would
    // call setSorting: again; the .ips proved that recursion crashes the launcher.
    _sorting = on;
    P17Retitle(self.editButton, on ? P17L(@"完成", @"Done") : P17L(@"调整顺序", @"Reorder"));
    [self refresh];
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView
{
    (void)tableView;
    return (NSInteger)self.sections.count;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section
{
    (void)tableView;
    switch (self.sections[(NSUInteger)section].integerValue) {
        case P17SecOn: return (NSInteger)self.on.count;
        case P17SecOff: return (NSInteger)self.off.count;
        case P17SecMissing: return (NSInteger)self.missing.count;
        case P17SecBad: return (NSInteger)self.bad.count;
        default: return (NSInteger)self.nested.count;
    }
}

- (CGFloat)tableView:(UITableView *)tableView heightForHeaderInSection:(NSInteger)section
{
    (void)tableView; (void)section;
    return 34;
}

- (UIView *)tableView:(UITableView *)tableView viewForHeaderInSection:(NSInteger)section
{
    UILabel *label = launcher_label(13, UIFontWeightSemibold, UIColor.secondaryLabelColor);
    switch (self.sections[(NSUInteger)section].integerValue) {
        case P17SecOn: label.text = self.sorting ? P17L(@"已启用（拖动排序）", @"Enabled (drag to sort)")
                                                  : P17L(@"已启用（加载顺序）", @"Enabled (load order)"); break;
        case P17SecOff: label.text = P17L(@"未启用", @"Disabled"); break;
        case P17SecMissing: label.text = P17L(@"启用了却没有目录", @"Enabled, but no folder"); break;
        case P17SecBad: label.text = P17L(@"游戏不认的目录", @"Folders the game cannot use"); break;
        default: label.text = P17L(@"套在子目录里（游戏不认）", @"Nested in subfolders (game cannot use)"); break;
    }
    UIView *view = [UIView new];
    view.backgroundColor = UIColor.clearColor;
    label.frame = CGRectMake(20, 6, tableView.bounds.size.width - 40, 24);
    [view addSubview:label];
    return view;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath
{
    P17ModCell *cell = [tableView dequeueReusableCellWithIdentifier:@"mod" forIndexPath:indexPath];
    cell.onToggle = nil;
    cell.switcher.hidden = YES;
    cell.switchWidth.constant = 0;
    cell.title.textColor = UIColor.labelColor;
    NSInteger kind = self.sections[(NSUInteger)indexPath.section].integerValue;
    if (kind == P17SecOn || kind == P17SecOff) {
        BOOL on = kind == P17SecOn;
        P17Mod *m = on ? self.on[(NSUInteger)indexPath.row] : self.off[(NSUInteger)indexPath.row];
        cell.title.text = m.displayName;
        cell.subtitle.text = P17ModSubtitle(m, P17ModStore.shared);
        if (!m.compatible)
            cell.title.textColor = UIColor.systemOrangeColor;
        if (!self.sorting) {
            cell.switcher.hidden = NO;
            cell.switchWidth.constant = 51;
            [cell.switcher setOn:on animated:NO];
            __weak P17ModsPageVC *ws = self;
            cell.onToggle = ^(BOOL want) { [ws setMod:m active:want]; };
        }
    } else if (kind == P17SecMissing) {
        cell.title.text = self.missing[(NSUInteger)indexPath.row];
        cell.subtitle.text = P17L(@"启用了，但 Mods/ 里没有它的目录（被删了，或换包时没带过来）。点一下把它从列表里去掉。",
                                  @"It is enabled, but its folder is absent from Mods/ (deleted or not carried over by a new package). Tap to remove it from the list.");
    } else if (kind == P17SecBad) {
        P17Mod *m = self.bad[(NSUInteger)indexPath.row];
        cell.title.text = m.duplicate ? [NSString stringWithFormat:P17L(@"%@（重复）", @"%@ (duplicate)"), m.displayName] : m.displayName;
        cell.subtitle.text = m.duplicate
            ? [NSString stringWithFormat:P17L(@"packageId %@ 与另一个目录重复，游戏只认排在前面的那个。点一下把它移到废纸篓。",
                @"packageId %@ duplicates another folder; the game uses the one listed first. Tap to move it to Trash."), m.plain]
            : P17L(@"About/About.xml 读不出，或没有 packageId。点一下把它移到废纸篓。",
                   @"About/About.xml cannot be read, or packageId is missing. Tap to move it to Trash.");
        cell.title.textColor = UIColor.systemRedColor;
    } else {
        cell.title.text = self.nested[(NSUInteger)indexPath.row];
        cell.subtitle.text = P17L(@"把里面各 mod 的文件夹挪到 Mods/ 的直接下面，游戏才认。",
                                  @"Move each mod folder directly under Mods/ for the game to see it.");
    }
    return cell;
}

- (BOOL)tableView:(UITableView *)tableView canEditRowAtIndexPath:(NSIndexPath *)indexPath
{
    (void)tableView;
    NSInteger kind = self.sections[(NSUInteger)indexPath.section].integerValue;
    return self.sorting ? kind == P17SecOn : (kind == P17SecOn || kind == P17SecOff || kind == P17SecBad);
}

- (BOOL)tableView:(UITableView *)tableView canMoveRowAtIndexPath:(NSIndexPath *)indexPath
{
    (void)tableView;
    return self.sorting && self.sections[(NSUInteger)indexPath.section].integerValue == P17SecOn;
}

- (UITableViewCellEditingStyle)tableView:(UITableView *)tableView editingStyleForRowAtIndexPath:(NSIndexPath *)indexPath
{
    (void)tableView; (void)indexPath;
    return UITableViewCellEditingStyleNone;   // 排序模式只有拖动柄，不出删除圈
}

- (BOOL)tableView:(UITableView *)tableView shouldIndentWhileEditingRowAtIndexPath:(NSIndexPath *)indexPath
{
    (void)tableView; (void)indexPath;
    return NO;
}

- (NSIndexPath *)tableView:(UITableView *)tableView targetIndexPathForMoveFromRowAtIndexPath:(NSIndexPath *)source
    toProposedIndexPath:(NSIndexPath *)proposed
{
    (void)tableView;
    if (self.sections.count == 0 || source.section != 0)
        return source;
    NSInteger row = proposed.section == 0 ? proposed.row : source.row;
    if (row >= (NSInteger)self.on.count)
        row = (NSInteger)self.on.count - 1;
    return [NSIndexPath indexPathForItem:row inSection:0];
}

- (void)tableView:(UITableView *)tableView moveRowAtIndexPath:(NSIndexPath *)from toIndexPath:(NSIndexPath *)to
{
    (void)tableView;
    P17Mod *m = self.on[(NSUInteger)from.row];
    NSMutableArray<P17Mod *> *order = [self.on mutableCopy];
    [order removeObjectAtIndex:(NSUInteger)from.row];
    [order insertObject:m atIndex:(NSUInteger)to.row];
    [P17ModStore.shared reorderActive:order];
    self.on = order;
    self.orderDirty = YES;
}

- (NSIndexPath *)tableView:(UITableView *)tableView willSelectRowAtIndexPath:(NSIndexPath *)indexPath
{
    (void)tableView;
    return self.sorting ? nil : indexPath;
}

- (UISwipeActionsConfiguration *)tableView:(UITableView *)tableView
    trailingSwipeActionsConfigurationForRowAtIndexPath:(NSIndexPath *)indexPath
{
    (void)tableView;
    NSInteger kind = self.sections[(NSUInteger)indexPath.section].integerValue;
    if (self.sorting || (kind != P17SecOn && kind != P17SecOff))
        return nil;
    P17Mod *m = kind == P17SecOn ? self.on[(NSUInteger)indexPath.row] : self.off[(NSUInteger)indexPath.row];
    if (m.official)
        return nil;
    __weak P17ModsPageVC *ws = self;
    UIContextualAction *trash = [UIContextualAction contextualActionWithStyle:UIContextualActionStyleDestructive
                                                                         title:P17L(@"废纸篓", @"Trash")
                                                                       handler:^(UIContextualAction *action, __kindof UIView *sourceView, void (^done)(BOOL)) {
        (void)action; (void)sourceView;
        [ws confirmTrash:m];
        done(NO);
    }];
    return [UISwipeActionsConfiguration configurationWithActions:@[trash]];
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath
{
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (self.sorting)
        return;
    NSInteger kind = self.sections[(NSUInteger)indexPath.section].integerValue;
    if (kind == P17SecOn)
        [self showDetail:self.on[(NSUInteger)indexPath.row] active:YES];
    else if (kind == P17SecOff)
        [self showDetail:self.off[(NSUInteger)indexPath.row] active:NO];
    else if (kind == P17SecMissing)
        [self confirmRemoveMissing:self.missing[(NSUInteger)indexPath.row]];
    else if (kind == P17SecBad)
        [self confirmTrash:self.bad[(NSUInteger)indexPath.row]];
}

// ---- 开关、详情、删除 ----

- (void)setMod:(P17Mod *)mod active:(BOOL)on
{
    [P17ModStore.shared setMod:mod active:on];
    boot_log([NSString stringWithFormat:@"Mod 管理：%@「%@」（%@）", on ? @"启用" : @"停用", mod.displayName, mod.plain]);
    [self persist];
}

- (void)showDetail:(P17Mod *)mod active:(BOOL)active
{
    P17ModStore *store = P17ModStore.shared;
    NSMutableArray<NSString *> *lines = [NSMutableArray array];
    [lines addObject:[NSString stringWithFormat:P17L(@"packageId：%@", @"packageId: %@"), mod.plain]];
    if (mod.author.length)
        [lines addObject:[NSString stringWithFormat:P17L(@"作者：%@", @"Author: %@"), mod.author]];
    if (mod.modVersion.length)
        [lines addObject:[NSString stringWithFormat:P17L(@"版本：%@", @"Version: %@"), mod.modVersion]];
    if (mod.supported.count)
        [lines addObject:[NSString stringWithFormat:P17L(@"支持游戏版本：%@", @"Supported game versions: %@"),
                          [mod.supported componentsJoinedByString:@", "]]];
    if (mod.workshop)
        [lines addObject:[NSString stringWithFormat:P17L(@"创意工坊：https://steamcommunity.com/sharedfiles/filedetails/?id=%llu",
                          @"Workshop: https://steamcommunity.com/sharedfiles/filedetails/?id=%llu"), mod.workshop]];
    [lines addObject:[NSString stringWithFormat:P17L(@"目录：%@", @"Folder: %@"), mod.folder.lastPathComponent]];
    if (mod.dependencies.count) {
        NSMutableArray<NSString *> *deps = [NSMutableArray array];
        for (NSString *d in mod.dependencies)
            [deps addObject:[NSString stringWithFormat:@"%@ %@（%@）", [store modForId:d] ? @"✓" : @"✗", P17Plain(d), d]];
        [lines addObject:[NSString stringWithFormat:P17L(@"依赖：%@", @"Dependencies: %@"),
                          [deps componentsJoinedByString:@", "]]];
    }
    if (mod.after.count || mod.forceAfter.count)
        [lines addObject:[NSString stringWithFormat:P17L(@"加载在这些之后：%@", @"Load after: %@"),
                          [[mod.after arrayByAddingObjectsFromArray:mod.forceAfter] componentsJoinedByString:@", "]]];
    if (mod.before.count || mod.forceBefore.count)
        [lines addObject:[NSString stringWithFormat:P17L(@"加载在这些之前：%@", @"Load before: %@"),
                          [[mod.before arrayByAddingObjectsFromArray:mod.forceBefore] componentsJoinedByString:@", "]]];
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:mod.displayName
                                                                    message:[lines componentsJoinedByString:@"\n"]
                                                             preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:active ? P17L(@"停用", @"Disable") : P17L(@"启用", @"Enable")
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *a) {
                                                (void)a;
                                                [self setMod:mod active:!active];
                                            }]];
    if (!mod.official) {
        [alert addAction:[UIAlertAction actionWithTitle:P17L(@"移到废纸篓", @"Move to Trash") style:UIAlertActionStyleDestructive
                                                handler:^(UIAlertAction *a) {
                                                    (void)a;
                                                    [self confirmTrash:mod];
                                                }]];
    }
    [alert addAction:[UIAlertAction actionWithTitle:P17L(@"好", @"OK") style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)confirmTrash:(P17Mod *)mod
{
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:
                                                                    [NSString stringWithFormat:P17L(@"把「%@」移到废纸篓？", @"Move %@ to Trash?"), mod.displayName]
                                                                    message:P17L(@"文件夹会挪到 Documents/mods-trash/（文件 App 里看得到，想恢复就挪回 Mods/），并从启用列表里去掉。",
                                                                                 @"The folder moves to Documents/mods-trash/ (visible in Files; move it back to Mods/ to restore it) and is removed from the enabled list.")
                                                             preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:P17L(@"移到废纸篓", @"Move to Trash") style:UIAlertActionStyleDestructive handler:^(UIAlertAction *a) {
        (void)a;
        [self trash:mod];
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:P17L(@"取消", @"Cancel") style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)trash:(P17Mod *)mod
{
    P17ModStore *store = P17ModStore.shared;
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *trashDir = [port17_docs_dir() stringByAppendingPathComponent:@"mods-trash"];
    [fm createDirectoryAtPath:trashDir withIntermediateDirectories:YES attributes:nil error:nil];
    NSString *dest = [trashDir stringByAppendingPathComponent:
                      [NSString stringWithFormat:@"%lld-%@", (long long)NSDate.date.timeIntervalSince1970, mod.folder.lastPathComponent]];
    NSError *error = nil;
    if (![fm moveItemAtPath:mod.folder toPath:dest error:&error]) {
        boot_log([NSString stringWithFormat:@"Mod 管理：移到废纸篓失败（%@）", error.localizedDescription ?: @"未知错误"]);
        launcher_alert(self, P17L(@"没移成", @"Could not move"),
                       [NSString stringWithFormat:P17L(@"「%@」没挪动：%@", @"Could not move %@: %@"),
                        mod.displayName, error.localizedDescription ?: P17L(@"未知错误", @"unknown error")]);
        return;
    }
    [store removeId:mod.plain];
    boot_log([NSString stringWithFormat:@"Mod 管理：「%@」（%@）移到 mods-trash/%@", mod.displayName, mod.plain, dest.lastPathComponent]);
    [self persist];
    launcher_mods_note_change();
}

- (void)confirmRemoveMissing:(NSString *)plain
{
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:
                                                                    [NSString stringWithFormat:P17L(@"把「%@」从列表里去掉？", @"Remove %@ from the list?"), plain]
                                                                    message:P17L(@"它启用了，但没有目录：从启用列表里移除后，「缺目录」就不再提示。",
                                                                                 @"It is enabled but has no folder. Removing it from the enabled list clears the missing-folder warning.")
                                                             preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:P17L(@"移除", @"Remove") style:UIAlertActionStyleDestructive handler:^(UIAlertAction *a) {
        (void)a;
        [P17ModStore.shared removeId:plain];
        [self persist];
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:P17L(@"取消", @"Cancel") style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (BOOL)moveActiveRowFrom:(NSIndexPath *)from to:(NSIndexPath *)to
{
    if (from.section != P17SecOn || to.section != P17SecOn ||
        from.row >= (NSInteger)self.on.count || to.row >= (NSInteger)self.on.count ||
        from.row == to.row || self.sortingBusy)
        return NO;
    NSMutableArray<P17Mod *> *order = [self.on mutableCopy];
    P17Mod *mod = order[(NSUInteger)from.row];
    [order removeObjectAtIndex:(NSUInteger)from.row];
    [order insertObject:mod atIndex:(NSUInteger)to.row];
    [P17ModStore.shared reorderActive:order];
    self.on = order;
    self.orderDirty = YES;
    return YES;
}

// 直接长按 mod 行拖动；不再依赖 UITableView 编辑模式的手柄。
- (void)dragMods:(UILongPressGestureRecognizer *)gesture
{
    if (self.sortingBusy)
        return;
    CGPoint location = [gesture locationInView:self.tableView];
    if (gesture.state == UIGestureRecognizerStateBegan) {
        NSIndexPath *path = [self.tableView indexPathForRowAtPoint:location];
        if (!path || path.section != P17SecOn || path.row >= (NSInteger)self.on.count)
            return;
        P17ModCell *cell = (P17ModCell *)[self.tableView cellForRowAtIndexPath:path];
        if (![cell isKindOfClass:P17ModCell.class])
            return;
        CGRect switchRect = [cell convertRect:cell.switcher.frame toView:self.tableView];
        if (CGRectContainsPoint(switchRect, location))
            return;
        [self.view endEditing:YES];
        self.dragSource = path;
        self.dragOffset = location.y - cell.frame.origin.y;
        UIView *snapshot = [cell snapshotViewAfterScreenUpdates:YES];
        if (!snapshot)
            return;
        snapshot.frame = cell.frame;
        snapshot.layer.cornerRadius = 12;
        snapshot.layer.masksToBounds = YES;
        snapshot.alpha = 0.94;
        self.dragSnapshot = snapshot;
        cell.hidden = YES;
        [self.tableView addSubview:snapshot];
        UIImpactFeedbackGenerator *haptic = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleMedium];
        [haptic impactOccurred];
        return;
    }
    if (gesture.state == UIGestureRecognizerStateChanged && self.dragSnapshot && self.dragSource) {
        CGRect frame = self.dragSnapshot.frame;
        frame.origin.y = location.y - self.dragOffset;
        self.dragSnapshot.frame = frame;

        NSIndexPath *target = [self.tableView indexPathForRowAtPoint:CGPointMake(
            self.tableView.bounds.size.width / 2.0, location.y)];
        if (!target)
            return;
        if (target.section != P17SecOn)
            target = [NSIndexPath indexPathForItem:self.dragSource.row inSection:P17SecOn];
        if (target.row >= (NSInteger)self.on.count)
            target = [NSIndexPath indexPathForItem:(NSInteger)self.on.count - 1 inSection:P17SecOn];
        if (target.row < 0)
            return;
        if (![self moveActiveRowFrom:self.dragSource to:target])
            return;
        NSIndexPath *old = self.dragSource;
        self.dragSource = target;
        [self.tableView reloadData];
        UITableViewCell *moved = [self.tableView cellForRowAtIndexPath:target];
        moved.hidden = YES;
        CGRect targetFrame = [self.tableView rectForRowAtIndexPath:target];
        CGRect snapshotFrame = self.dragSnapshot.frame;
        snapshotFrame.origin.y = old.row < target.row ? targetFrame.origin.y + targetFrame.size.height - self.dragSnapshot.frame.size.height
                                                      : targetFrame.origin.y;
        self.dragSnapshot.frame = snapshotFrame;
        return;
    }
    if ((gesture.state == UIGestureRecognizerStateEnded ||
         gesture.state == UIGestureRecognizerStateCancelled ||
         gesture.state == UIGestureRecognizerStateFailed) && self.dragSnapshot) {
        [self.dragSnapshot removeFromSuperview];
        self.dragSnapshot = nil;
        self.dragSource = nil;
        if (self.orderDirty)
            [self persist];
        else
            [self.tableView reloadData];
    }
}

- (void)autoSortTapped:(UIButton *)sender
{
    (void)sender;
    P17ModStore *store = P17ModStore.shared;
    if (self.sortingBusy || !P17ModStore.shared.configLoaded)
        return;
    self.sortingBusy = YES;
    store.sortRunning = YES;
    [self refresh];
    __weak P17ModsPageVC *ws = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSArray<P17Mod *> *order = nil;
        NSString *report = [store autoSort:&order];
        dispatch_async(dispatch_get_main_queue(), ^{
            store.sortRunning = NO;
            P17ModsPageVC *me = ws;
            if (!me)
                return;
            me.sortingBusy = NO;
            if (order)
                [store reorderActive:order];
            me.orderDirty = NO;
            if ([me persist] == nil) {
                boot_log(@"Mod 管理：自动排序");
                launcher_show_text(me, P17L(@"自动排序", @"Auto sort"), report);
            }
        });
    });
}

- (void)resetTapped:(UIButton *)sender
{
    (void)sender;
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:P17L(@"恢复默认的 mod 列表？",
                                                                    @"Reset the mod list to default?")
                                                                    message:P17L(@"只留 RimWorld 核心和官方内容，其它的全部停用（文件不动，随时能再开）。",
                                                                                 @"Only RimWorld Core and official content stay enabled; everything else is disabled (files are untouched, so you can re-enable them any time).")
                                                             preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:P17L(@"恢复默认", @"Reset default") style:UIAlertActionStyleDestructive handler:^(UIAlertAction *a) {
        (void)a;
        [P17ModStore.shared resetDefault];
        boot_log(@"Mod 管理：恢复默认列表");
        [self persist];
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:P17L(@"取消", @"Cancel") style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

@end
