// UMMenuTweak.mm — Universal Mod Menu (injected dylib): a GameGuardian /
// iOSGod-style memory value editor for locally owned games/apps.
//
// Workflow mirrors classic value scanners: type a value you can read in
// the game (e.g. coins = 0), search process memory, change the value in
// the game, refine with More/Less/Same until few candidates remain, then
// edit (Set) or freeze (lock) the survivors to any amount you like.
//
// Edits are LOCAL process memory only: server-tracked/online values and
// encrypted/obfuscated counters will not stick. Use on offline or
// single-player games; Restore undoes edits. This code is original to
// this project and contains no third-party game assets.

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>
#import <mach/mach.h>
#import <mach/vm_region.h>
#import <dlfcn.h>
#import <mach-o/dyld.h>
#import <mach-o/loader.h>
#import <string.h>
#import <stdlib.h>
#import <unistd.h>
#import <vector>
#import <map>
#import "UMIconData.h"
#import <mutex>
#import <atomic>
#import <functional>

// ---------------------------------------------------------------------------
// Value types + parsing/formatting
// ---------------------------------------------------------------------------

typedef enum {
    UMTypeI8 = 0, UMTypeI16, UMTypeI32, UMTypeI64, UMTypeF32, UMTypeF64
} UMType;

static size_t UMTypeSize(UMType t) {
    switch (t) {
        case UMTypeI8: return 1;
        case UMTypeI16: return 2;
        case UMTypeI32: return 4;
        case UMTypeI64: return 8;
        case UMTypeF32: return 4;
        case UMTypeF64: return 8;
    }
    return 4;
}

static BOOL UMTypeIsFloat(UMType t) { return t == UMTypeF32 || t == UMTypeF64; }

// Parse user text into raw little-endian bits (+numeric views).
static BOOL UMParseValue(NSString *text, UMType type, uint64_t *bitsOut, int64_t *intOut, double *dblOut) {
    if (!text || !text.length) return NO;
    const char *s = text.UTF8String;
    char *end = NULL;
    if (UMTypeIsFloat(type)) {
        double d = strtod(s, &end);
        if (end == s) return NO;
        if (dblOut) *dblOut = d;
        if (intOut) *intOut = (int64_t)d;
        if (type == UMTypeF32) {
            float f = (float)d;
            uint32_t b = 0;
            memcpy(&b, &f, 4);
            if (bitsOut) *bitsOut = b;
        } else {
            uint64_t b = 0;
            memcpy(&b, &d, 8);
            if (bitsOut) *bitsOut = b;
        }
        return YES;
    }
    long long v = strtoll(s, &end, 0); // accepts decimal and 0x hex
    if (end == s) return NO;
    // Reject trailing junk (but allow trailing whitespace).
    while (end && *end) {
        if (*end != ' ' && *end != '\t') return NO;
        end++;
    }
    if (intOut) *intOut = v;
    if (dblOut) *dblOut = (double)v;
    if (bitsOut) {
        switch (type) {
            case UMTypeI8: *bitsOut = (uint64_t)(uint8_t)v; break;
            case UMTypeI16: *bitsOut = (uint64_t)(uint16_t)v; break;
            case UMTypeI32: *bitsOut = (uint64_t)(uint32_t)v; break;
            case UMTypeI64: *bitsOut = (uint64_t)v; break;
            default: *bitsOut = (uint64_t)v; break;
        }
    }
    return YES;
}

static NSString *UMFormatBits(UMType type, uint64_t bits) {
    switch (type) {
        case UMTypeI8: return [NSString stringWithFormat:@"%d", (int)(int8_t)bits];
        case UMTypeI16: return [NSString stringWithFormat:@"%d", (int)(int16_t)bits];
        case UMTypeI32: return [NSString stringWithFormat:@"%d", (int)(int32_t)bits];
        case UMTypeI64: return [NSString stringWithFormat:@"%lld", (long long)(int64_t)bits];
        case UMTypeF32: {
            float f;
            uint32_t b = (uint32_t)bits;
            memcpy(&f, &b, 4);
            return [NSString stringWithFormat:@"%.6g", (double)f];
        }
        case UMTypeF64: {
            double d;
            memcpy(&d, &bits, 8);
            return [NSString stringWithFormat:@"%.6g", d];
        }
    }
    return @"?";
}

static double UMNumericValue(UMType type, uint64_t bits) {
    // Int64 range exceeds exact double range for huge I64 values; that is
    // acceptable for refine comparisons (More/Less on coin counts etc.).
    if (UMTypeIsFloat(type)) {
        if (type == UMTypeF32) {
            float f;
            uint32_t b = (uint32_t)bits;
            memcpy(&f, &b, 4);
            return f;
        }
        double d;
        memcpy(&d, &bits, 8);
        return d;
    }
    return (double)(int64_t)bits;
}

// ---------------------------------------------------------------------------
// Raw memory access (our own process)
// ---------------------------------------------------------------------------

static BOOL UMReadBits(uint64_t addr, size_t sz, uint64_t *outBits) {
    uint64_t v = 0;
    vm_offset_t outSize = 0;
    kern_return_t kr = vm_read_overwrite(mach_task_self(), (vm_address_t)addr, sz, (vm_offset_t)&v, &outSize);
    if (kr != KERN_SUCCESS || outSize != sz) return NO;
    if (outBits) *outBits = v;
    return YES;
}

static BOOL UMWriteBits(uint64_t addr, uint64_t bits, size_t sz) {
    kern_return_t kr = vm_write(mach_task_self(), (vm_address_t)addr, (vm_offset_t)&bits, (mach_msg_type_number_t)sz);
    return kr == KERN_SUCCESS;
}

struct UMRegion { uint64_t addr; uint64_t size; };

// Enumerate readable+writable regions (recursing into submaps), skipping
// the region covered by this dylib's own image so the search field's own
// stored value does not self-match.
// vm_region_recurse (32-bit compat symbol) is declared in the iOS SDK
// headers but not exported on arm64 iOS, so a direct reference fails to
// link. Resolve the _64 recurse entry point at runtime instead, and fall
// back to plain vm_region_64 stepping if it is unavailable. This mirrors
// how other in-process iOS scanners enumerate memory: the menu runs
// inside the game process, so no sandbox escape is needed to read/write
// our own address space.
typedef kern_return_t (*UMRegionRecurse64Fn)(vm_map_t, vm_address_t *, vm_size_t *,
                                             natural_t *, vm_region_recurse_info_64_t,
                                             mach_msg_type_number_t *, mach_port_t *);
static UMRegionRecurse64Fn UMGetRecurse64(void) {
    static UMRegionRecurse64Fn fn = NULL;
    static BOOL tried = NO;
    if (!tried) {
        tried = YES;
        void *p = dlsym(RTLD_DEFAULT, "vm_region_recurse_64");
        if (!p) p = dlsym(RTLD_DEFAULT, "mach_vm_region_recurse");
        fn = (UMRegionRecurse64Fn)p;
    }
    return fn;
}

static void UMEnumRegionsRec(vm_map_t task, vm_address_t start, uint64_t endLimit,
                             natural_t depth, std::vector<UMRegion> &out,
                             uint64_t exBase, uint64_t exEnd) {
    UMRegionRecurse64Fn recurse = UMGetRecurse64();
    if (recurse) {
        vm_address_t address = start;
        while (address < endLimit) {
            vm_size_t size = 0;
            natural_t d = depth;
            struct vm_region_submap_info_64 info;
            mach_msg_type_number_t cnt = VM_REGION_SUBMAP_INFO_COUNT_64;
            mach_port_t objectName = MACH_PORT_NULL;
            kern_return_t kr = recurse(task, &address, &size, &d,
                                       (vm_region_recurse_info_64_t)&info, &cnt, &objectName);
            if (kr != KERN_SUCCESS) break;
            if (size == 0) break;
            if (address >= endLimit) break;
            uint64_t curAddr = address;
            uint64_t curSize = size;
            if (info.is_submap) {
                UMEnumRegionsRec(task, curAddr, curAddr + curSize, depth + 1, out, exBase, exEnd);
            } else if ((info.protection & VM_PROT_READ) && (info.protection & VM_PROT_WRITE)) {
                uint64_t e = curAddr + curSize;
                BOOL overlapExcluded = exEnd > exBase && curAddr < exEnd && e > exBase;
                if (!overlapExcluded && curSize <= (256ull << 20)) {
                    out.push_back({curAddr, curSize});
                }
            }
            address = curAddr + curSize;
        }
        return;
    }
    // Fallback: step with vm_region_64. BASIC_INFO cannot flag submaps,
    // so skip very large regions (likely submap containers/guards) and
    // rely on the scanner's per-chunk read failures to skip any holes.
    vm_address_t address = start;
    while (address < endLimit) {
        vm_size_t size = 0;
        struct vm_region_basic_info_64 info;
        mach_msg_type_number_t cnt = VM_REGION_BASIC_INFO_COUNT_64;
        mach_port_t objectName = MACH_PORT_NULL;
        kern_return_t kr = vm_region_64(task, &address, &size, VM_REGION_BASIC_INFO_64,
                                        (vm_region_info_t)&info, &cnt, &objectName);
        if (kr != KERN_SUCCESS) break;
        if (size == 0) break;
        if (address >= endLimit) break;
        uint64_t curAddr = address;
        uint64_t curSize = size;
        if ((info.protection & VM_PROT_READ) && (info.protection & VM_PROT_WRITE)) {
            uint64_t e = curAddr + curSize;
            BOOL overlapExcluded = exEnd > exBase && curAddr < exEnd && e > exBase;
            if (!overlapExcluded && curSize <= (256ull << 20)) {
                out.push_back({curAddr, curSize});
            }
        }
        if (curAddr + curSize <= address) break; // overflow guard
        address = curAddr + curSize;
    }
}

static BOOL UMOwnImageRange(uint64_t *baseOut, uint64_t *endOut) {
    Dl_info info;
    if (dladdr((void *)&UMOwnImageRange, &info) == 0 || !info.dli_fbase) return NO;
    const struct mach_header *hdr = (const struct mach_header *)info.dli_fbase;
    uint64_t base = (uint64_t)hdr;
    uint64_t end = base + sizeof(struct mach_header_64);
    const uint8_t *p = (const uint8_t *)hdr + ((hdr->magic == MH_MAGIC_64) ? sizeof(struct mach_header_64)
                                                                            : sizeof(struct mach_header));
    for (uint32_t i = 0; i < hdr->ncmds; i++) {
        const struct load_command *lc = (const struct load_command *)p;
        if (lc->cmdsize == 0) break;
        if (lc->cmd == LC_SEGMENT_64 && hdr->magic == MH_MAGIC_64) {
            const struct segment_command_64 *seg = (const struct segment_command_64 *)lc;
            uint64_t segEnd = seg->vmaddr + seg->vmsize;
            if (segEnd > end) end = segEnd;
        }
        p += lc->cmdsize;
    }
    *baseOut = base;
    *endOut = end;
    return YES;
}

// ---------------------------------------------------------------------------
// Scan/refine/edit/freeze engine
// ---------------------------------------------------------------------------

typedef enum {
    UMRefineSame = 0, UMRefineIncreased, UMRefineDecreased, UMRefineChanged
} UMRefineMode;

struct UMMatch { uint64_t addr; uint64_t bits; };
struct UMOrig { uint64_t bits; size_t size; };

@interface UMEngine : NSObject
+ (instancetype)sharedEngine;
- (NSUInteger)matchCount;
- (uint64_t)addressAtIndex:(NSUInteger)i;
- (NSString *)valueStringAtIndex:(NSUInteger)i type:(UMType)type;
- (void)cancelScan;
- (void)searchText:(NSString *)text type:(UMType)type
        progress:(void (^)(NSString *))progress
       completion:(void (^)(BOOL truncated, BOOL cancelled, NSUInteger count))completion;
- (void)refineMode:(UMRefineMode)mode type:(UMType)type
        completion:(void (^)(NSUInteger count))completion;
- (NSUInteger)editAllText:(NSString *)text type:(UMType)type;
- (BOOL)editIndex:(NSUInteger)i text:(NSString *)text type:(UMType)type;
- (NSUInteger)restoreAll;
- (BOOL)startFreezeText:(NSString *)text type:(UMType)type;
- (void)updateFreezeText:(NSString *)text type:(UMType)type;
- (void)stopFreeze;
- (BOOL)isFrozen;
- (UMType)currentType;
- (void)clearAll;
- (BOOL)writeMatchAt:(UMMatch &)m bits:(uint64_t)bits type:(UMType)type;
@end

@implementation UMEngine {
    std::vector<UMMatch> _matches;
    std::map<uint64_t, UMOrig> _originals;
    std::mutex _lock;
    std::atomic<bool> _cancel;
    std::atomic<bool> _frozen;
    std::atomic<bool> _freezeStop;
    uint64_t _freezeBits;
    size_t _freezeSize;
    std::vector<uint64_t> _freezeAddrs;
    UMType _type;
}

+ (instancetype)sharedEngine {
    static UMEngine *s;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ s = [[UMEngine alloc] init]; });
    return s;
}

- (instancetype)init {
    if (self = [super init]) {
        _cancel = false;
        _frozen = false;
        _freezeStop = false;
        _freezeBits = 0;
        _freezeSize = 4;
        _type = UMTypeI32;
    }
    return self;
}

- (UMType)currentType {
    std::lock_guard<std::mutex> g(_lock);
    return _type;
}

- (NSUInteger)matchCount {
    std::lock_guard<std::mutex> g(_lock);
    return _matches.size();
}

- (uint64_t)addressAtIndex:(NSUInteger)i {
    std::lock_guard<std::mutex> g(_lock);
    if (i >= _matches.size()) return 0;
    return _matches[i].addr;
}

- (NSString *)valueStringAtIndex:(NSUInteger)i type:(UMType)type {
    uint64_t addr = [self addressAtIndex:i];
    if (!addr) return @"?";
    uint64_t bits = 0;
    if (!UMReadBits(addr, UMTypeSize(type), &bits)) return @"<gone>";
    return UMFormatBits(type, bits);
}

- (void)cancelScan { _cancel = true; }

- (void)clearAll {
    [self stopFreeze];
    std::lock_guard<std::mutex> g(_lock);
    _matches.clear();
    _originals.clear();
}

- (void)searchText:(NSString *)text type:(UMType)type
        progress:(void (^)(NSString *))progress
       completion:(void (^)(BOOL, BOOL, NSUInteger))completion {
    uint64_t targetBits = 0;
    if (!UMParseValue(text, type, &targetBits, NULL, NULL)) {
        if (completion) completion(NO, NO, 0);
        return;
    }
    {
        std::lock_guard<std::mutex> g(_lock);
        _type = type;
        _matches.clear();
        _originals.clear();
    }
    _cancel = false;
    size_t tsz = UMTypeSize(type);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        uint64_t exBase = 0, exEnd = 0;
        (void)UMOwnImageRange(&exBase, &exEnd);
        std::vector<UMRegion> regions;
        UMEnumRegionsRec(mach_task_self(), 0, UINT64_MAX, 0, regions, exBase, exEnd);
        uint64_t totalBytes = 0;
        for (auto &r : regions) totalBytes += r.size;

        const NSUInteger kCap = 100000;
        std::vector<UMMatch> found;
        BOOL truncated = NO;
        uint64_t scanned = 0;
        int progressTick = 0;
        std::vector<char> buf(1 << 20);
        for (auto &rg : regions) {
            if (_cancel.load() || truncated) break;
            uint64_t off = 0;
            while (off < rg.size && !_cancel.load() && !truncated) {
                uint64_t chunk = rg.size - off;
                if (chunk > buf.size()) chunk = buf.size();
                vm_offset_t outLen = 0;
                kern_return_t kr = vm_read_overwrite(mach_task_self(),
                                                          (vm_address_t)(rg.addr + off),
                                                          (mach_msg_type_number_t)chunk,
                                                          (vm_offset_t)buf.data(), &outLen);
                if (kr == KERN_SUCCESS && outLen >= tsz) {
                    for (uint64_t o = 0; o + tsz <= outLen; o += tsz) {
                        uint64_t bits = 0;
                        memcpy(&bits, buf.data() + o, tsz);
                        if (bits == targetBits) {
                            found.push_back({rg.addr + off + o, bits});
                            if (found.size() >= kCap) { truncated = YES; break; }
                        }
                    }
                    scanned += outLen;
                }
                off += chunk;
                if (progress && (++progressTick % 16 == 0)) {
                    NSString *msg = [NSString stringWithFormat:@"Scanning… %llu / %llu MB",
                                     (unsigned long long)(scanned >> 20),
                                     (unsigned long long)(totalBytes >> 20)];
                    void (^p)(NSString *) = progress;
                    dispatch_async(dispatch_get_main_queue(), ^{ p(msg); });
                }
            }
        }
        BOOL cancelled = _cancel.load();
        {
            std::lock_guard<std::mutex> g(_lock);
            if (!cancelled) _matches = found;
        }
        NSUInteger count = 0;
        {
            std::lock_guard<std::mutex> g(_lock);
            count = _matches.size();
        }
        if (completion) dispatch_async(dispatch_get_main_queue(), ^{ completion(truncated, cancelled, count); });
    });
}

- (void)refineMode:(UMRefineMode)mode type:(UMType)type
        completion:(void (^)(NSUInteger))completion {
    size_t tsz = UMTypeSize(type);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        std::vector<UMMatch> kept;
        {
            std::lock_guard<std::mutex> g(_lock);
            _type = type;
            for (auto &m : _matches) {
                uint64_t cur = 0;
                if (!UMReadBits(m.addr, tsz, &cur)) continue; // region gone: drop
                BOOL keep = NO;
                switch (mode) {
                    case UMRefineSame: keep = (cur == m.bits); break;
                    case UMRefineChanged: keep = (cur != m.bits); break;
                    case UMRefineIncreased: keep = UMNumericValue(type, cur) > UMNumericValue(type, m.bits); break;
                    case UMRefineDecreased: keep = UMNumericValue(type, cur) < UMNumericValue(type, m.bits); break;
                }
                if (keep) kept.push_back({m.addr, cur});
            }
            _matches = kept;
        }
        if (completion) dispatch_async(dispatch_get_main_queue(), ^{ completion(kept.size()); });
    });
}

- (BOOL)writeMatchAt:(UMMatch &)m bits:(uint64_t)bits type:(UMType)type {
    size_t tsz = UMTypeSize(type);
    if (_originals.find(m.addr) == _originals.end()) {
        uint64_t cur = 0;
        if (UMReadBits(m.addr, tsz, &cur)) {
            _originals[m.addr] = {cur, tsz};
        }
    }
    return UMWriteBits(m.addr, bits, tsz);
}

- (NSUInteger)editAllText:(NSString *)text type:(UMType)type {
    uint64_t bits = 0;
    if (!UMParseValue(text, type, &bits, NULL, NULL)) return 0;
    NSUInteger written = 0;
    {
        std::lock_guard<std::mutex> g(_lock);
        _type = type;
        for (auto &m : _matches) {
            if ([self writeMatchAt:m bits:bits type:type]) {
                m.bits = bits;
                written++;
            }
        }
    }
    if (_frozen.load()) [self updateFreezeText:text type:type];
    return written;
}

- (BOOL)editIndex:(NSUInteger)i text:(NSString *)text type:(UMType)type {
    uint64_t bits = 0;
    if (!UMParseValue(text, type, &bits, NULL, NULL)) return NO;
    std::lock_guard<std::mutex> g(_lock);
    _type = type;
    if (i >= _matches.size()) return NO;
    BOOL ok = [self writeMatchAt:_matches[i] bits:bits type:type];
    if (ok) _matches[i].bits = bits;
    return ok;
}

- (NSUInteger)restoreAll {
    [self stopFreeze];
    NSUInteger n = 0;
    std::lock_guard<std::mutex> g(_lock);
    for (auto &kv : _originals) {
        if (UMWriteBits(kv.first, kv.second.bits, kv.second.size)) n++;
    }
    _originals.clear();
    return n;
}

- (BOOL)isFrozen { return _frozen.load(); }

- (BOOL)startFreezeText:(NSString *)text type:(UMType)type {
    uint64_t bits = 0;
    if (!UMParseValue(text, type, &bits, NULL, NULL)) return NO;
    {
        std::lock_guard<std::mutex> g(_lock);
        _type = type;
        _freezeBits = bits;
        _freezeSize = UMTypeSize(type);
        _freezeAddrs.clear();
        for (auto &m : _matches) _freezeAddrs.push_back(m.addr);
        if (_freezeAddrs.empty()) return NO;
    }
    _freezeStop = false;
    _frozen = true;
    NSThread *th = [[NSThread alloc] initWithTarget:self selector:@selector(freezeLoop) object:nil];
    th.name = @"UMFreeze";
    [th start];
    return YES;
}

- (void)updateFreezeText:(NSString *)text type:(UMType)type {
    uint64_t bits = 0;
    if (!UMParseValue(text, type, &bits, NULL, NULL)) return;
    std::lock_guard<std::mutex> g(_lock);
    _freezeBits = bits;
    _freezeSize = UMTypeSize(type);
    _type = type;
}

- (void)stopFreeze {
    _freezeStop = true;
    _frozen = false;
}

- (void)freezeLoop {
    while (!_freezeStop.load()) {
        uint64_t bits;
        size_t sz;
        std::vector<uint64_t> addrs;
        {
            std::lock_guard<std::mutex> g(_lock);
            bits = _freezeBits;
            sz = _freezeSize;
            addrs = _freezeAddrs;
        }
        for (uint64_t a : addrs) {
            if (_freezeStop.load()) break;
            (void)UMWriteBits(a, bits, sz);
        }
        usleep(120000);
    }
    _frozen = false;
}

@end

// Liquid-glass helpers (Apple grey: ultra-thin blur + grey wash + diagonal
// sheen + hairline border; shadow on the outer view, effects clipped inside).
static UIView *UMGlassSheenView(CGRect frame) {
    UIView *v = [[UIView alloc] initWithFrame:frame];
    v.userInteractionEnabled = NO;
    v.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    CAGradientLayer *g = [CAGradientLayer layer];
    g.frame = v.bounds;
    g.colors = @[(__bridge id)[[UIColor whiteColor] colorWithAlphaComponent:0.22].CGColor,
                 (__bridge id)[UIColor clearColor].CGColor,
                 (__bridge id)[[UIColor blackColor] colorWithAlphaComponent:0.05].CGColor];
    g.locations = @[@0.0, @0.45, @1.0];
    g.startPoint = CGPointMake(0, 0);
    g.endPoint = CGPointMake(1, 1);
    [v.layer addSublayer:g];
    return v;
}

static void UMGlassShadow(UIView *view) {
    view.layer.shadowColor = [UIColor blackColor].CGColor;
    view.layer.shadowOpacity = 0.20;
    view.layer.shadowRadius = 22;
    view.layer.shadowOffset = CGSizeMake(0, 10);
}

// Floating-button artwork (embedded JPEG, decoded once).
static UIImage *UMIconImage(void) {
    static UIImage *img;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSData *data = [NSData dataWithBytes:kUMIconJpeg length:kUMIconJpegLen];
        img = [UIImage imageWithData:data];
    });
    return img;
}

// Glass segmented control (blur track + white pill that spring-slides).
@interface UMGlassSeg : UIView
@property (nonatomic, assign) NSInteger selectedIndex;
@property (nonatomic, copy) void (^onSelect)(NSInteger index);
- (instancetype)initWithTitles:(NSArray<NSString *> *)titles;
- (void)setSelectedIndex:(NSInteger)index animated:(BOOL)animated notify:(BOOL)notify;
@end

@implementation UMGlassSeg {
    UIView *_pill;
    NSMutableArray<UIButton *> *_buttons;
}

- (instancetype)initWithTitles:(NSArray<NSString *> *)titles {
    self = [super initWithFrame:CGRectZero];
    if (self) {
        self.backgroundColor = [UIColor clearColor];
        UIVisualEffectView *blur = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemUltraThinMaterial]];
        blur.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        [self addSubview:blur];
        UIView *wash = [[UIView alloc] initWithFrame:CGRectZero];
        wash.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        wash.backgroundColor = [[UIColor systemGrayColor] colorWithAlphaComponent:0.14];
        wash.userInteractionEnabled = NO;
        [self addSubview:wash];
        _pill = [[UIView alloc] initWithFrame:CGRectZero];
        _pill.backgroundColor = [UIColor systemBackgroundColor];
        _pill.layer.shadowColor = [UIColor blackColor].CGColor;
        _pill.layer.shadowOpacity = 0.12;
        _pill.layer.shadowRadius = 4;
        _pill.layer.shadowOffset = CGSizeMake(0, 2);
        _pill.userInteractionEnabled = NO;
        [self addSubview:_pill];
        _buttons = [NSMutableArray array];
        for (NSString *t in titles) {
            UIButton *b = [UIButton buttonWithType:UIButtonTypeCustom];
            [b setTitle:t forState:UIControlStateNormal];
            b.titleLabel.font = [UIFont systemFontOfSize:12 weight:UIFontWeightSemibold];
            [b setTitleColor:[UIColor secondaryLabelColor] forState:UIControlStateNormal];
            [b addTarget:self action:@selector(segTapped:) forControlEvents:UIControlEventTouchUpInside];
            [self addSubview:b];
            [_buttons addObject:b];
        }
        _selectedIndex = 0;
    }
    return self;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    self.layer.cornerRadius = self.bounds.size.height / 2.0;
    self.clipsToBounds = YES;
    CGFloat inset = 4;
    CGFloat segW = _buttons.count ? (self.bounds.size.width - inset * 2) / (CGFloat)_buttons.count : 0;
    for (NSUInteger i = 0; i < _buttons.count; i++) {
        _buttons[i].frame = CGRectMake(inset + (CGFloat)i * segW, inset, segW, self.bounds.size.height - inset * 2);
        [_buttons[i] setTitleColor:(i == (NSUInteger)_selectedIndex) ? [UIColor labelColor]
                                                                  : [UIColor secondaryLabelColor]
                                                forState:UIControlStateNormal];
    }
    _pill.frame = CGRectMake(inset + (CGFloat)_selectedIndex * segW, inset, segW, self.bounds.size.height - inset * 2);
    _pill.layer.cornerRadius = (self.bounds.size.height - inset * 2) / 2.0;
}

- (void)setSelectedIndex:(NSInteger)index animated:(BOOL)animated notify:(BOOL)notify {
    _selectedIndex = index;
    CGFloat inset = 4;
    CGFloat segW = _buttons.count ? (self.bounds.size.width - inset * 2) / (CGFloat)_buttons.count : 0;
    CGRect target = CGRectMake(inset + (CGFloat)index * segW, inset, segW, self.bounds.size.height - inset * 2);
    if (animated) {
        [UIView animateWithDuration:0.45 delay:0 usingSpringWithDamping:0.8 initialSpringVelocity:0.7
                            options:UIViewAnimationOptionAllowUserInteraction animations:^{
            self->_pill.frame = target;
            for (NSUInteger i = 0; i < self->_buttons.count; i++) {
                [self->_buttons[i] setTitleColor:(i == (NSUInteger)index) ? [UIColor labelColor]
                                                                        : [UIColor secondaryLabelColor]
                                      forState:UIControlStateNormal];
            }
        } completion:nil];
    } else {
        _pill.frame = target;
        [self layoutSubviews];
    }
    if (notify && self.onSelect) self.onSelect(index);
}

- (void)segTapped:(UIButton *)sender {
    NSInteger idx = (NSInteger)[_buttons indexOfObject:sender];
    if (idx == NSNotFound) return;
    [self setSelectedIndex:idx animated:YES notify:YES];
}

@end

// ---------------------------------------------------------------------------
// Menu UI (passthrough window + draggable glass button/panel, like the
// Chess44 tweak shell, self-contained here)
// ---------------------------------------------------------------------------

@interface UMPassthroughWindow : UIWindow
@end

@implementation UMPassthroughWindow
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    UIView *hit = [super hitTest:point withEvent:event];
    if (hit == self || hit == self.rootViewController.view) return nil;
    return hit;
}
@end

@interface UMOverlayView : UIView
@end

@implementation UMOverlayView
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    UIView *hit = [super hitTest:point withEvent:event];
    return hit == self ? nil : hit;
}
@end

@interface UMManager : NSObject
@property (nonatomic, strong) UIWindow *window;
@property (nonatomic, strong) UIView *panel;
@property (nonatomic, strong) UIButton *floatButton;
@property (nonatomic, strong) UITextField *searchField;
@property (nonatomic, strong) UITextField *editField;
@property (nonatomic, strong) UMGlassSeg *typeSeg;
@property (nonatomic, strong) UILabel *statusLabel;
@property (nonatomic, strong) UIScrollView *resultsScroll;
@property (nonatomic, strong) UISwitch *freezeSwitch;
@property (nonatomic, assign) BOOL panelOpen;
@property (nonatomic, assign) BOOL scanning;
@property (nonatomic, assign) CGPoint dragStartCenter;
@property (nonatomic, assign) CGPoint dragStartLocation;
@property (nonatomic, assign) BOOL dragMoved;
@property (nonatomic, assign) CGPoint panelRestCenter;
@property (nonatomic, strong) NSMutableArray<UITextField *> *rowFields;
+ (instancetype)sharedManager;
- (void)install;
- (void)buttonPressed;
- (void)buttonReleased;
- (void)glassButtonDown:(UIButton *)sender;
- (void)glassButtonUp:(UIButton *)sender;
- (UMType)selectedType;
- (void)setStatus:(NSString *)text;
- (void)rebuildRows;
@end

@implementation UMManager

+ (instancetype)sharedManager {
    static UMManager *s;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ s = [[UMManager alloc] init]; });
    return s;
}

- (UMType)selectedType {
    switch (self.typeSeg.selectedIndex) {
        case 1: return UMTypeF32;
        case 2: return UMTypeI64;
        case 3: return UMTypeF64;
        case 4: return UMTypeI16;
        case 5: return UMTypeI8;
        default: return UMTypeI32;
    }
}

- (void)setStatus:(NSString *)text {
    self.statusLabel.text = text;
}

- (UIButton *)makeButton:(NSString *)title action:(SEL)sel frame:(CGRect)frame primary:(BOOL)primary {
    UIButton *b = [UIButton buttonWithType:UIButtonTypeCustom];
    b.frame = frame;
    [b setTitle:title forState:UIControlStateNormal];
    b.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
    if (primary) {
        b.backgroundColor = [[UIColor systemBlueColor] colorWithAlphaComponent:0.88];
        [b setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    } else {
        b.backgroundColor = [[UIColor whiteColor] colorWithAlphaComponent:0.14];
        [b setTitleColor:[UIColor labelColor] forState:UIControlStateNormal];
        b.layer.borderWidth = 0.5;
        b.layer.borderColor = [[UIColor whiteColor] colorWithAlphaComponent:0.35].CGColor;
    }
    b.layer.cornerRadius = frame.size.height / 2.0;
    b.clipsToBounds = YES;
    [b addTarget:self action:sel forControlEvents:UIControlEventTouchUpInside];
    // Press spring: shrink on touch-down, restore on release.
    [b addTarget:self action:@selector(glassButtonDown:) forControlEvents:UIControlEventTouchDown];
    [b addTarget:self action:@selector(glassButtonUp:) forControlEvents:UIControlEventTouchUpOutside | UIControlEventTouchCancel];
    return b;
}

- (void)glassButtonDown:(UIButton *)sender {
    [UIView animateWithDuration:0.35 delay:0 usingSpringWithDamping:0.7 initialSpringVelocity:0.5
                        options:UIViewAnimationOptionAllowUserInteraction animations:^{
        sender.transform = CGAffineTransformMakeScale(0.94, 0.94);
    } completion:nil];
}

- (void)glassButtonUp:(UIButton *)sender {
    [UIView animateWithDuration:0.5 delay:0 usingSpringWithDamping:0.6 initialSpringVelocity:0.8
                        options:UIViewAnimationOptionAllowUserInteraction animations:^{
        sender.transform = CGAffineTransformIdentity;
    } completion:nil];
}

- (UITextField *)makeField:(NSString *)placeholder frame:(CGRect)frame {
    UITextField *f = [[UITextField alloc] initWithFrame:frame];
    f.placeholder = placeholder;
    f.borderStyle = UITextBorderStyleRoundedRect;
    f.keyboardType = UIKeyboardTypeNumbersAndPunctuation;
    f.font = [UIFont systemFontOfSize:14];
    f.textColor = [UIColor labelColor];
    f.tintColor = [UIColor labelColor];
    f.backgroundColor = [UIColor tertiarySystemFillColor];
    f.layer.borderWidth = 0.5;
    f.layer.borderColor = [[UIColor separatorColor] colorWithAlphaComponent:0.6].CGColor;
    f.layer.cornerRadius = frame.size.height / 2.0;
    f.autocorrectionType = UITextAutocorrectionTypeNo;
    f.clearButtonMode = UITextFieldViewModeWhileEditing;
    return f;
}

- (void)install {
    if (self.window) return;
    UIWindowScene *scene = nil;
    for (UIScene *s in UIApplication.sharedApplication.connectedScenes) {
        if (![s isKindOfClass:[UIWindowScene class]]) continue;
        UIWindowScene *ws = (UIWindowScene *)s;
        if (ws.activationState == UISceneActivationStateForegroundActive) { scene = ws; break; }
        if (!scene) scene = ws;
    }
    CGRect bounds = scene ? scene.coordinateSpace.bounds : UIScreen.mainScreen.bounds;
    UIWindow *window = scene ? [[UMPassthroughWindow alloc] initWithWindowScene:scene]
                             : [[UMPassthroughWindow alloc] initWithFrame:bounds];
    window.frame = bounds;
    self.window = window;
    window.windowLevel = UIWindowLevelAlert + 100;
    window.backgroundColor = [UIColor clearColor];

    UIViewController *rootVC = [[UIViewController alloc] init];
    UMOverlayView *root = [[UMOverlayView alloc] initWithFrame:bounds];
    root.backgroundColor = [UIColor clearColor];
    rootVC.view = root;
    window.rootViewController = rootVC;

    // Floating button: custom artwork in a glass circle, press/drag springs.
    UIButton *btn = [UIButton buttonWithType:UIButtonTypeCustom];
    btn.frame = CGRectMake(bounds.size.width - 88, bounds.size.height - 200, 64, 64);
    UMGlassShadow(btn);
    UIView *btnGlass = [[UIView alloc] initWithFrame:btn.bounds];
    btnGlass.layer.cornerRadius = 32;
    btnGlass.layer.masksToBounds = YES;
    btnGlass.layer.borderWidth = 0.5;
    btnGlass.layer.borderColor = [[UIColor whiteColor] colorWithAlphaComponent:0.45].CGColor;
    btnGlass.userInteractionEnabled = NO;
    UIImageView *iconView = [[UIImageView alloc] initWithFrame:btnGlass.bounds];
    iconView.image = UMIconImage();
    iconView.contentMode = UIViewContentModeScaleAspectFill;
    iconView.clipsToBounds = YES;
    [btnGlass addSubview:iconView];
    [btnGlass addSubview:UMGlassSheenView(btnGlass.bounds)];
    [btn addSubview:btnGlass];
    [btn sendSubviewToBack:btnGlass];
    [btn addTarget:self action:@selector(buttonPressed) forControlEvents:UIControlEventTouchDown];
    [btn addTarget:self action:@selector(floatTapped) forControlEvents:UIControlEventTouchUpInside];
    [btn addTarget:self action:@selector(buttonReleased) forControlEvents:UIControlEventTouchUpOutside | UIControlEventTouchCancel];
    self.floatButton = btn;
    [root addSubview:btn];
    UIPanGestureRecognizer *btnPan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(handleDrag:)];
    [btn addGestureRecognizer:btnPan];

    // Panel: liquid-glass card (blur + grey wash + sheen + hairline);
    // shadow on the outer view, clipped content inside.
    CGFloat pw = MIN(bounds.size.width - 24, 380);
    UIView *panel = [[UIView alloc] initWithFrame:CGRectMake(12, 70, pw, 600)];
    panel.backgroundColor = [UIColor clearColor];
    UMGlassShadow(panel);
    panel.hidden = YES;
    self.panel = panel;
    [root addSubview:panel];
    UIPanGestureRecognizer *panelPan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(handleDrag:)];
    [panel addGestureRecognizer:panelPan];
    self.panelRestCenter = panel.center;
    UIView *clip = [[UIView alloc] initWithFrame:panel.bounds];
    clip.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    clip.backgroundColor = [UIColor clearColor];
    clip.layer.cornerRadius = 26;
    clip.layer.masksToBounds = YES;
    clip.layer.borderWidth = 0.5;
    clip.layer.borderColor = [[UIColor whiteColor] colorWithAlphaComponent:0.35].CGColor;
    [panel addSubview:clip];
    UIVisualEffectView *blur = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemUltraThinMaterial]];
    blur.frame = clip.bounds;
    blur.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [clip addSubview:blur];
    UIView *wash = [[UIView alloc] initWithFrame:clip.bounds];
    wash.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    wash.backgroundColor = [[UIColor systemGrayColor] colorWithAlphaComponent:0.14];
    wash.userInteractionEnabled = NO;
    [clip addSubview:wash];
    [clip addSubview:UMGlassSheenView(clip.bounds)];

    CGFloat y = 14;
    UILabel *title = [[UILabel alloc] initWithFrame:CGRectMake(16, y, pw - 32, 22)];
    title.text = @"Universal Mod Menu";
    title.font = [UIFont systemFontOfSize:16 weight:UIFontWeightBold];
    title.textColor = [UIColor labelColor];
    [clip addSubview:title];
    y += 26;
    UILabel *sub = [[UILabel alloc] initWithFrame:CGRectMake(16, y, pw - 32, 16)];
    sub.text = @"Memory value editor · search, refine, edit, freeze";
    sub.font = [UIFont systemFontOfSize:11];
    sub.textColor = [UIColor secondaryLabelColor];
    [clip addSubview:sub];
    y += 24;

    self.searchField = [self makeField:@"Current value (coins, ammo…)" frame:CGRectMake(16, y, pw - 32, 36)];
    [clip addSubview:self.searchField];
    y += 44;

    self.typeSeg = [[UMGlassSeg alloc] initWithTitles:@[@"I32", @"F32", @"I64", @"F64", @"I16", @"I8"]];
    self.typeSeg.frame = CGRectMake(16, y, pw - 32, 32);
    [self.typeSeg setSelectedIndex:0 animated:NO notify:NO];
    [clip addSubview:self.typeSeg];
    y += 42;

    CGFloat bw = (pw - 44) / 2.0;
    [clip addSubview:[self makeButton:@"Search" action:@selector(searchTapped) frame:CGRectMake(16, y, bw, 36) primary:YES]];
    [clip addSubview:[self makeButton:@"Clear" action:@selector(clearTapped) frame:CGRectMake(16 + bw + 12, y, bw, 36) primary:NO]];
    y += 44;
    CGFloat rw = (pw - 52) / 4.0;
    [clip addSubview:[self makeButton:@"Same" action:@selector(refineSame) frame:CGRectMake(16, y, rw, 32) primary:NO]];
    [clip addSubview:[self makeButton:@"More" action:@selector(refineMore) frame:CGRectMake(24 + rw, y, rw, 32) primary:NO]];
    [clip addSubview:[self makeButton:@"Less" action:@selector(refineLess) frame:CGRectMake(32 + rw * 2, y, rw, 32) primary:NO]];
    [clip addSubview:[self makeButton:@"Changed" action:@selector(refineChanged) frame:CGRectMake(40 + rw * 3, y, rw, 32) primary:NO]];
    y += 40;

    self.editField = [self makeField:@"Set all to…" frame:CGRectMake(16, y, pw - 140, 36)];
    [clip addSubview:self.editField];
    [clip addSubview:[self makeButton:@"Set All" action:@selector(setAllTapped) frame:CGRectMake(pw - 116, y, 100, 36) primary:NO]];
    y += 44;

    UILabel *freezeLabel = [[UILabel alloc] initWithFrame:CGRectMake(16, y, 110, 30)];
    freezeLabel.text = @"Freeze value";
    freezeLabel.font = [UIFont systemFontOfSize:13];
    freezeLabel.textColor = [UIColor labelColor];
    [clip addSubview:freezeLabel];
    self.freezeSwitch = [[UISwitch alloc] initWithFrame:CGRectMake(126, y, 54, 30)];
    self.freezeSwitch.onTintColor = [UIColor systemGreenColor];
    [self.freezeSwitch addTarget:self action:@selector(freezeToggled) forControlEvents:UIControlEventValueChanged];
    [clip addSubview:self.freezeSwitch];
    [clip addSubview:[self makeButton:@"Restore" action:@selector(restoreTapped) frame:CGRectMake(pw - 116, y, 100, 32) primary:NO]];
    y += 38;

    self.resultsScroll = [[UIScrollView alloc] initWithFrame:CGRectMake(12, y, pw - 24, 168)];
    self.resultsScroll.backgroundColor = [[UIColor secondarySystemBackgroundColor] colorWithAlphaComponent:0.6];
    self.resultsScroll.layer.cornerRadius = 10;
    [clip addSubview:self.resultsScroll];
    y += 176;

    self.statusLabel = [[UILabel alloc] initWithFrame:CGRectMake(16, y, pw - 32, 150)];
    self.statusLabel.font = [UIFont systemFontOfSize:11.5];
    self.statusLabel.textColor = [UIColor secondaryLabelColor];
    self.statusLabel.numberOfLines = 0;
    self.statusLabel.text = @"How to: 1) Note coins in game. 2) Type the value, Search. "
        @"3) Spend/earn in game, tap More/Less/Changed until few results. "
        @"4) Set All (or per-row Set) to your amount, or Freeze to lock it.\n"
        @"Local memory only — online/server values won't stick.";
    [clip addSubview:self.statusLabel];

    [window makeKeyAndVisible];
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:[UIWindowScene class]]) continue;
        BOOL restored = NO;
        for (UIWindow *w in ((UIWindowScene *)scene).windows) {
            if (w != window && w.windowLevel == UIWindowLevelNormal) { [w makeKeyWindow]; restored = YES; break; }
        }
        if (restored) break;
    }
}

- (void)handleDrag:(UIPanGestureRecognizer *)gesture {
    UIView *v = gesture.view;
    UIView *root = v.superview;
    if (!v || !root) return;
    if (gesture.state == UIGestureRecognizerStateBegan) {
        self.dragStartCenter = v.center;
        self.dragStartLocation = [gesture locationInView:root];
        if (v == self.floatButton) self.dragMoved = NO;
    } else if (gesture.state == UIGestureRecognizerStateChanged) {
        if (v == self.floatButton) self.dragMoved = YES;
        CGPoint loc = [gesture locationInView:root];
        CGFloat halfW = v.bounds.size.width / 2.0;
        CGFloat halfH = v.bounds.size.height / 2.0;
        CGFloat cx = loc.x - (self.dragStartLocation.x - self.dragStartCenter.x);
        CGFloat cy = loc.y - (self.dragStartLocation.y - self.dragStartCenter.y);
        CGFloat maxX = MAX(root.bounds.size.width - halfW, halfW);
        CGFloat maxY = MAX(root.bounds.size.height - halfH, halfH);
        v.center = CGPointMake(MIN(MAX(cx, halfW), maxX), MIN(MAX(cy, halfH), maxY));
    } else if (gesture.state == UIGestureRecognizerStateEnded || gesture.state == UIGestureRecognizerStateCancelled) {
        if (v == self.floatButton) [self buttonReleased];
        if (v == self.panel) self.panelRestCenter = v.center;
    }
}

- (void)buttonPressed {
    [UIView animateWithDuration:0.35 delay:0 usingSpringWithDamping:0.7 initialSpringVelocity:0.5
                        options:UIViewAnimationOptionAllowUserInteraction animations:^{
        self.floatButton.transform = CGAffineTransformMakeScale(0.88, 0.88);
    } completion:nil];
}

- (void)buttonReleased {
    [UIView animateWithDuration:0.5 delay:0 usingSpringWithDamping:0.6 initialSpringVelocity:0.8
                        options:UIViewAnimationOptionAllowUserInteraction animations:^{
        self.floatButton.transform = CGAffineTransformIdentity;
    } completion:nil];
}

- (void)floatTapped {
    [self buttonReleased];
    if (self.dragMoved) { self.dragMoved = NO; return; }
    self.panelOpen = !self.panelOpen;
    UIView *panel = self.panel;
    UIButton *btn = self.floatButton;
    if (!panel || !btn) { if (panel) panel.hidden = !self.panelOpen; return; }
    if (self.panelOpen) {
        // Morph: spring out of the icon button into the panel.
        CGPoint target = self.panelRestCenter;
        if (CGPointEqualToPoint(target, CGPointZero)) target = panel.center;
        panel.hidden = NO;
        panel.center = btn.center;
        panel.transform = CGAffineTransformMakeScale(0.82, 0.82);
        panel.alpha = 0;
        [UIView animateWithDuration:0.55 delay:0 usingSpringWithDamping:0.82 initialSpringVelocity:0.6
                            options:UIViewAnimationOptionAllowUserInteraction | UIViewAnimationOptionBeginFromCurrentState
                         animations:^{
            panel.center = target;
            panel.transform = CGAffineTransformIdentity;
            panel.alpha = 1;
            btn.alpha = 0.5;
            btn.transform = CGAffineTransformMakeScale(0.85, 0.85);
        } completion:nil];
        [self rebuildRows];
    } else {
        // Morph back into the button.
        CGPoint btnCenter = btn.center;
        [UIView animateWithDuration:0.32 delay:0 options:UIViewAnimationOptionCurveEaseIn | UIViewAnimationOptionAllowUserInteraction | UIViewAnimationOptionBeginFromCurrentState
                         animations:^{
            panel.center = btnCenter;
            panel.transform = CGAffineTransformMakeScale(0.82, 0.82);
            panel.alpha = 0;
            btn.alpha = 1;
            btn.transform = CGAffineTransformIdentity;
        } completion:^(BOOL finished) {
            (void)finished;
            panel.hidden = YES;
            panel.transform = CGAffineTransformIdentity;
            panel.alpha = 1;
            panel.center = self.panelRestCenter;
        }];
    }
}

- (void)searchTapped {
    [self.searchField resignFirstResponder];
    [self.editField resignFirstResponder];
    UMEngine *engine = [UMEngine sharedEngine];
    if (self.scanning) {
        [engine cancelScan];
        [self setStatus:@"Cancelling scan…"];
        return;
    }
    NSString *text = [self.searchField.text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
    if (!text.length) {
        [self setStatus:@"Type the current value first (exact coins/ammo you see in game)."];
        return;
    }
    UMType type = [self selectedType];
    uint64_t bits = 0;
    if (!UMParseValue(text, type, &bits, NULL, NULL)) {
        [self setStatus:@"Couldn't parse that value for the selected type."];
        return;
    }
    self.scanning = YES;
    [self setStatus:@"Scanning memory…"];
    __weak UMManager *weakSelf = self;
    [engine searchText:text type:type
            progress:^(NSString *msg) { [weakSelf setStatus:msg]; }
          completion:^(BOOL truncated, BOOL cancelled, NSUInteger count) {
        UMManager *s = weakSelf;
        s.scanning = NO;
        if (cancelled) {
            [s setStatus:@"Scan cancelled."];
            return;
        }
        NSString *msg = [NSString stringWithFormat:@"Found %lu result(s). Change the value in game, then tap More/Less/Changed to refine.",
                         (unsigned long)count];
        if (truncated) msg = [msg stringByAppendingString:@" (stopped at cap — refine with a fresh search after changing the value)"];
        [s setStatus:msg];
        [s rebuildRows];
    }];
}

- (void)doRefine:(UMRefineMode)mode {
    UMEngine *engine = [UMEngine sharedEngine];
    if (self.scanning) return;
    if ([engine matchCount] == 0) {
        [self setStatus:@"No results to refine — run a Search first."];
        return;
    }
    __weak UMManager *weakSelf = self;
    [engine refineMode:mode type:[self selectedType] completion:^(NSUInteger count) {
        UMManager *s = weakSelf;
        [s setStatus:[NSString stringWithFormat:@"Refined: %lu result(s) left. Repeat until few remain, then Set/Freeze.",
                      (unsigned long)count]];
        [s rebuildRows];
    }];
}

- (void)refineSame { [self doRefine:UMRefineSame]; }
- (void)refineMore { [self doRefine:UMRefineIncreased]; }
- (void)refineLess { [self doRefine:UMRefineDecreased]; }
- (void)refineChanged { [self doRefine:UMRefineChanged]; }

- (void)clearTapped {
    [[UMEngine sharedEngine] clearAll];
    self.freezeSwitch.on = NO;
    self.editField.text = @"";
    [self setStatus:@"Cleared. Search a value to start again."];
    [self rebuildRows];
}

- (void)setAllTapped {
    [self.editField resignFirstResponder];
    NSString *text = [self.editField.text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
    if (!text.length) text = self.searchField.text;
    UMEngine *engine = [UMEngine sharedEngine];
    if ([engine matchCount] == 0) {
        [self setStatus:@"No results — Search first, then refine."];
        return;
    }
    NSUInteger n = [engine editAllText:text type:[self selectedType]];
    if (n == 0) {
        [self setStatus:@"Set failed (unparsable value, or nothing written)."];
    } else {
        [self setStatus:[NSString stringWithFormat:@"Wrote %@ to %lu address(es). Check the game — if it snaps back, Freeze it.", text, (unsigned long)n]];
    }
    [self rebuildRows];
}

- (void)freezeToggled {
    UMEngine *engine = [UMEngine sharedEngine];
    if (self.freezeSwitch.on) {
        if ([engine matchCount] == 0) {
            self.freezeSwitch.on = NO;
            [self setStatus:@"No results to freeze — Search first."];
            return;
        }
        NSString *text = [self.editField.text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
        if (!text.length) text = self.searchField.text;
        if ([engine startFreezeText:text type:[self selectedType]]) {
            [self setStatus:[NSString stringWithFormat:@"Frozen at %@. Edit the field + Set All to change the frozen amount.", text]];
        } else {
            self.freezeSwitch.on = NO;
            [self setStatus:@"Freeze failed (unparsable value?)."];
        }
    } else {
        [engine stopFreeze];
        [self setStatus:@"Freeze off."];
    }
}

- (void)restoreTapped {
    self.freezeSwitch.on = NO;
    NSUInteger n = [[UMEngine sharedEngine] restoreAll];
    [self setStatus:[NSString stringWithFormat:@"Restored %lu original value(s).", (unsigned long)n]];
    [self rebuildRows];
}

- (void)rowSetTapped:(UIButton *)sender {
    UMEngine *engine = [UMEngine sharedEngine];
    NSUInteger idx = (NSUInteger)sender.tag;
    if (idx >= self.rowFields.count) return;
    NSString *text = [self.rowFields[idx].text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
    BOOL ok = [engine editIndex:idx text:text type:[self selectedType]];
    [self setStatus:ok ? [NSString stringWithFormat:@"Wrote %@ at row %lu.", text, (unsigned long)idx + 1]
                      : @"Row write failed (unparsable?)."];
    [self rebuildRows];
}

- (void)rebuildRows {
    UMEngine *engine = [UMEngine sharedEngine];
    UMType type = [self selectedType];
    for (UIView *v in [self.resultsScroll.subviews copy]) [v removeFromSuperview];
    self.rowFields = [NSMutableArray array];
    NSUInteger count = [engine matchCount];
    NSUInteger shown = MIN(count, (NSUInteger)60);
    CGFloat y = 6;
    for (NSUInteger i = 0; i < shown; i++) {
        uint64_t addr = [engine addressAtIndex:i];
        NSString *val = [engine valueStringAtIndex:i type:type];
        UILabel *lab = [[UILabel alloc] initWithFrame:CGRectMake(6, y, 150, 28)];
        lab.text = [NSString stringWithFormat:@"0x%llx = %@", (unsigned long long)addr, val];
        lab.font = [UIFont monospacedSystemFontOfSize:11 weight:UIFontWeightRegular];
        lab.textColor = [UIColor labelColor];
        [self.resultsScroll addSubview:lab];

        UITextField *f = [self makeField:@"" frame:CGRectMake(160, y, 96, 28)];
        f.text = val;
        f.font = [UIFont monospacedSystemFontOfSize:12 weight:UIFontWeightRegular];
        [self.resultsScroll addSubview:f];
        [self.rowFields addObject:f];

        UIButton *setBtn = [self makeButton:@"Set" action:@selector(rowSetTapped:) frame:CGRectMake(262, y, 52, 28) primary:NO];
        setBtn.tag = (NSInteger)i;
        [self.resultsScroll addSubview:setBtn];
        y += 34;
    }
    if (count == 0) {
        UILabel *lab = [[UILabel alloc] initWithFrame:CGRectMake(10, 10, 300, 28)];
        lab.text = @"No results yet.";
        lab.font = [UIFont systemFontOfSize:12];
        lab.textColor = [UIColor secondaryLabelColor];
        [self.resultsScroll addSubview:lab];
        y = 40;
    }
    self.resultsScroll.contentSize = CGSizeMake(0, y + 6);
}

@end

// ---------------------------------------------------------------------------
// Entry point
// ---------------------------------------------------------------------------

__attribute__((constructor))
static void UMMenuTweakEntry(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        __block int attempts = 0;
        __block void (^attempt)(void);
        attempt = ^{
            BOOL ready = NO;
            for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
                if (![scene isKindOfClass:[UIWindowScene class]]) continue;
                for (UIWindow *w in ((UIWindowScene *)scene).windows) {
                    if (w.windowLevel == UIWindowLevelNormal) { ready = YES; break; }
                }
                if (ready) break;
            }
            if (ready) {
                [[UMManager sharedManager] install];
            } else if (++attempts < 120) {
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                               dispatch_get_main_queue(), attempt);
            }
        };
        attempt();
    });
}
