// Per-game WTF/Config.wtf CVar manager: safe allowlisted parser, Gamepad Mode and Graphics Preset
// helpers, and symlink-refusing atomic writer. Foundation only so SPCompanionTests tests it directly.
//
// Privacy (CLAUDE.md): Config.wtf can hold account identifiers (accountName, accountList, realmName).
// The allowlisted APIs enforce an explicit allowlist of managed CVars (GamePadEnable + 28 graphics
// and frame-pacing CVars + 2 cellular/network CVars): every other line is treated as an opaque
// string, never inspected beyond its CVar name, never returned by readers, and never logged.
#import "spconfig.h"
#include <errno.h>
#include <fcntl.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>
#include <xlocale.h>

const NSUInteger SPConfigMaxFileBytes = 1024u * 1024u;

NSString *const SPConfigUpscalingRenderScale = @"0.85";
NSString *const SPConfigUpscalingResampleQuality = @"3";
NSString *const SPConfigUpscalingResampleSharpness = @"0.5";
const double SPConfigUpscalingScaleValue = 0.85;

static NSArray<NSString *> *upscaling_cvar_keys(void) {
    static NSArray<NSString *> *keys;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        keys = @[@"RenderScale", @"ResampleQuality", @"ResampleSharpness"];
    });
    return keys;
}

static const NSUInteger max_dir_depth = 64;
static const NSUInteger max_value_length = 32;
static const int max_conflict_attempts = 3;

// ---- allowlist and presets

NSArray<NSString *> *sp_config_graphics_cvars(void) {
    static NSArray<NSString *> *cvars;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        cvars = @[
            @"graphicsQuality",
            @"RenderScale",
            @"ResampleQuality",
            @"ResampleSharpness",
            @"textureFilteringMode",
            @"graphicsShadowQuality",
            @"shadowRt",
            @"graphicsLightMode",
            @"giQuality",
            @"graphicsLiquidDetail",
            @"graphicsPBRLiquidDetail",
            @"graphicsParticleDensity",
            @"graphicsSpellDensity",
            @"graphicsSSAO",
            @"graphicsDepthEffects",
            @"graphicsComputeEffects",
            @"graphicsOutlineMode",
            @"graphicsProjectedTextures",
            @"graphicsViewDistance",
            @"graphicsEnvironmentDetail",
            @"graphicsGroundClutter",
            @"MSAAQuality",
            @"ffxAntiAliasingMode",
            @"GxMaxFrameLatency",
            @"useMaxFPS",
            @"maxFPS",
            @"useMaxFPSBk",
            @"maxFPSBk",
        ];
    });
    return cvars;
}

NSArray<NSString *> *sp_config_network_cvars(void) {
    static NSArray<NSString *> *cvars;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        cvars = @[
            @"worldPreloadNonCritical",
            @"useIPv6",
        ];
    });
    return cvars;
}

NSArray<NSString *> *sp_config_allowlisted_cvars(void) {
    static NSArray<NSString *> *all;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSMutableArray<NSString *> *list = [NSMutableArray arrayWithObject:@"GamePadEnable"];
        [list addObjectsFromArray:sp_config_graphics_cvars()];
        [list addObjectsFromArray:sp_config_network_cvars()];
        all = [list copy];
    });
    return all;
}

static NSString *_Nullable canonical_cvar_name(NSString *raw) {
    static NSDictionary<NSString *, NSString *> *byLower;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSMutableDictionary<NSString *, NSString *> *map = [NSMutableDictionary dictionary];
        for (NSString *name in sp_config_allowlisted_cvars()) {
            map[name.lowercaseString] = name;
        }
        byLower = [map copy];
    });
    if (![raw isKindOfClass:NSString.class] || !raw.length) return nil;
    return byLower[raw.lowercaseString];
}

// Forever-only CVars (giQuality, graphicsLightMode, graphicsPBRLiquidDetail) are not registered
// by Retail or Classic-engine builds and are stripped on exit; Classic-engine flavors additionally
// strip graphicsViewDistance and shadowRt.
static BOOL is_classic_flavor(NSString *_Nullable flavor) {
    if (![flavor isKindOfClass:NSString.class]) return NO;
    return [flavor isEqualToString:@"classic_era"] ||
           [flavor isEqualToString:@"anniversary"] ||
           [flavor isEqualToString:@"classic"];
}

static BOOL is_forever_only_cvar(NSString *key) {
    return [key isEqualToString:@"giQuality"] ||
           [key isEqualToString:@"graphicsLightMode"] ||
           [key isEqualToString:@"graphicsPBRLiquidDetail"];
}

static BOOL is_classic_stripped_cvar(NSString *key) {
    return [key isEqualToString:@"graphicsViewDistance"] ||
           [key isEqualToString:@"shadowRt"] ||
           is_forever_only_cvar(key);
}

// Forever uses its own compiled-in CVar defaults (verified against Forever build 71139 CVars.lua).
static BOOL is_forever_flavor(NSString *_Nullable flavor) {
    return [flavor isKindOfClass:NSString.class] && [flavor isEqualToString:@"forever"];
}

NSString *sp_graphics_preset_name(SPGraphicsPreset preset) {
    switch (preset) {
        case SPGraphicsPresetBattery: return @"Battery / Handheld";
        case SPGraphicsPresetEndurance: return @"Cool 60 (Endurance)";
        case SPGraphicsPresetBalanced: return @"Balanced";
        case SPGraphicsPresetHigh: return @"High";
        case SPGraphicsPresetCustom:
        default: return @"Custom";
    }
}

NSString *sp_graphics_preset_slug(SPGraphicsPreset preset) {
    switch (preset) {
        case SPGraphicsPresetBattery: return @"battery";
        case SPGraphicsPresetEndurance: return @"endurance";
        case SPGraphicsPresetBalanced: return @"balanced";
        case SPGraphicsPresetHigh: return @"high";
        case SPGraphicsPresetCustom:
        default: return @"custom";
    }
}

SPGraphicsPreset sp_graphics_preset_from_slug(NSString *slug) {
    if (![slug isKindOfClass:NSString.class]) return SPGraphicsPresetCustom;
    NSString *s = slug.lowercaseString;
    if ([s isEqualToString:@"battery"]) return SPGraphicsPresetBattery;
    if ([s isEqualToString:@"endurance"]) return SPGraphicsPresetEndurance;
    if ([s isEqualToString:@"balanced"]) return SPGraphicsPresetBalanced;
    if ([s isEqualToString:@"high"]) return SPGraphicsPresetHigh;
    return SPGraphicsPresetCustom;
}

NSDictionary<NSString *, NSString *> *sp_config_preset_cvars(SPGraphicsPreset preset) {
    // Verified against Blizzard's Graphics.lua and CVars.lua across Classic Era, MoP Classic,
    // Retail, and Forever (build 71139 / 1.60.1.71619). Key hardware-proven invariants:
    // - GxMaxFrameLatency is ALWAYS "3" (triple buffering): "2" + vsync "1" hard-locks 60 Hz
    //   iOS displays to 30.0 fps whenever pipelined frame time crosses 16.67 ms.
    // - useMaxFPS is "0" so an in-engine 60 fps cap never fights 60 Hz VSync (120 Hz iPads can
    //   use Slashplayed's Settings > Display > Frame Rate cap).
    // - giQuality is NEVER "0": "0" disables indirect bounce lighting and crushes Silvermoon
    //   shadows to black; Forever's Secondary Lighting cost is tuned via graphicsLightMode instead.
    // - Menu-tier CVars (graphicsViewDistance, graphicsComputeEffects, graphicsShadowQuality) are
    //   preferred over raw farclip/horizonClip/volumeFogLevel/shadowBlendCascades overrides.
    switch (preset) {
        case SPGraphicsPresetBattery:
            return @{
                @"graphicsQuality": @"2",
                @"RenderScale": @"0.65",
                @"ResampleQuality": @"3",
                @"ResampleSharpness": @"0.0",
                @"textureFilteringMode": @"3",
                @"graphicsShadowQuality": @"1",
                @"shadowRt": @"0",
                @"graphicsLightMode": @"0",
                @"giQuality": @"1",
                @"graphicsLiquidDetail": @"0",
                @"graphicsPBRLiquidDetail": @"0",
                @"graphicsParticleDensity": @"1",
                @"graphicsSpellDensity": @"0",
                @"graphicsSSAO": @"0",
                @"graphicsDepthEffects": @"0",
                @"graphicsComputeEffects": @"0",
                @"graphicsOutlineMode": @"0",
                @"graphicsProjectedTextures": @"1",
                @"graphicsViewDistance": @"2",
                @"graphicsEnvironmentDetail": @"2",
                @"graphicsGroundClutter": @"1",
                @"MSAAQuality": @"0",
                @"ffxAntiAliasingMode": @"1",
                @"GxMaxFrameLatency": @"3",
                @"useMaxFPS": @"0",
                @"maxFPS": @"60",
                @"useMaxFPSBk": @"1",
                @"maxFPSBk": @"8",
            };
        case SPGraphicsPresetEndurance:
            return @{
                @"graphicsQuality": @"3",
                @"RenderScale": @"0.8",
                @"ResampleQuality": @"3",
                @"ResampleSharpness": @"0.0",
                @"textureFilteringMode": @"4",
                @"graphicsShadowQuality": @"2",
                @"shadowRt": @"0",
                @"graphicsLightMode": @"0",
                @"giQuality": @"1",
                @"graphicsLiquidDetail": @"1",
                @"graphicsPBRLiquidDetail": @"0",
                @"graphicsParticleDensity": @"2",
                @"graphicsSpellDensity": @"1",
                @"graphicsSSAO": @"1",
                @"graphicsDepthEffects": @"0",
                @"graphicsComputeEffects": @"1",
                @"graphicsOutlineMode": @"1",
                @"graphicsProjectedTextures": @"1",
                @"graphicsViewDistance": @"4",
                @"graphicsEnvironmentDetail": @"4",
                @"graphicsGroundClutter": @"3",
                @"MSAAQuality": @"0",
                @"ffxAntiAliasingMode": @"4",
                @"GxMaxFrameLatency": @"3",
                @"useMaxFPS": @"0",
                @"maxFPS": @"60",
                @"useMaxFPSBk": @"1",
                @"maxFPSBk": @"8",
            };
        case SPGraphicsPresetBalanced:
            return @{
                @"graphicsQuality": @"5",
                @"RenderScale": @"1.0",
                @"ResampleQuality": @"3",
                @"ResampleSharpness": @"0.2",
                @"textureFilteringMode": @"4",
                @"graphicsShadowQuality": @"2",
                @"shadowRt": @"0",
                @"graphicsLightMode": @"1",
                @"giQuality": @"1",
                @"graphicsLiquidDetail": @"1",
                @"graphicsPBRLiquidDetail": @"0",
                @"graphicsParticleDensity": @"2",
                @"graphicsSpellDensity": @"1",
                @"graphicsSSAO": @"1",
                @"graphicsDepthEffects": @"1",
                @"graphicsComputeEffects": @"1",
                @"graphicsOutlineMode": @"1",
                @"graphicsProjectedTextures": @"1",
                @"graphicsViewDistance": @"4",
                @"graphicsEnvironmentDetail": @"4",
                @"graphicsGroundClutter": @"3",
                @"MSAAQuality": @"0",
                @"ffxAntiAliasingMode": @"4",
                @"GxMaxFrameLatency": @"3",
                @"useMaxFPS": @"0",
                @"maxFPS": @"60",
                @"useMaxFPSBk": @"1",
                @"maxFPSBk": @"15",
            };
        case SPGraphicsPresetHigh:
            return @{
                @"graphicsQuality": @"7",
                @"RenderScale": @"1.0",
                @"ResampleQuality": @"3",
                @"ResampleSharpness": @"0.2",
                @"textureFilteringMode": @"5",
                @"graphicsShadowQuality": @"3",
                @"shadowRt": @"0",
                @"graphicsLightMode": @"2",
                @"giQuality": @"2",
                @"graphicsLiquidDetail": @"2",
                @"graphicsPBRLiquidDetail": @"1",
                @"graphicsParticleDensity": @"3",
                @"graphicsSpellDensity": @"2",
                @"graphicsSSAO": @"2",
                @"graphicsDepthEffects": @"2",
                @"graphicsComputeEffects": @"2",
                @"graphicsOutlineMode": @"2",
                @"graphicsProjectedTextures": @"1",
                @"graphicsViewDistance": @"6",
                @"graphicsEnvironmentDetail": @"6",
                @"graphicsGroundClutter": @"5",
                @"MSAAQuality": @"1",
                @"ffxAntiAliasingMode": @"4",
                @"GxMaxFrameLatency": @"3",
                @"useMaxFPS": @"0",
                @"maxFPS": @"0",
                @"useMaxFPSBk": @"1",
                @"maxFPSBk": @"15",
            };
        case SPGraphicsPresetCustom:
        default:
            return @{};
    }
}

// WoW's compiled-in CVar defaults per flavor (Blizzard CVars.lua across live, forever build 71139,
// classic_era, and classic). WoW drops a CVar line from Config.wtf on exit when its value equals the
// client's default, so detection treats a missing line as matching ONLY when the preset's expected
// value equals that flavor's default (and all non-default CVars of the preset are explicitly present).
static NSDictionary<NSString *, NSString *> *wow_cvar_defaults_for_flavor(NSString *_Nullable flavor) {
    if (is_forever_flavor(flavor)) {
        static NSDictionary<NSString *, NSString *> *foreverDefaults;
        static dispatch_once_t once;
        dispatch_once(&once, ^{
            foreverDefaults = @{
                @"graphicsQuality": @"5",
                @"RenderScale": @"1.0",
                @"ResampleQuality": @"3",
                @"ResampleSharpness": @"0.2",
                @"textureFilteringMode": @"5",
                @"graphicsShadowQuality": @"3",
                @"shadowRt": @"0",
                @"graphicsLightMode": @"2",
                @"giQuality": @"1",
                @"graphicsLiquidDetail": @"2",
                @"graphicsPBRLiquidDetail": @"1",
                @"graphicsParticleDensity": @"3",
                @"graphicsSpellDensity": @"1",
                @"graphicsSSAO": @"3",
                @"graphicsDepthEffects": @"3",
                @"graphicsComputeEffects": @"2",
                @"graphicsOutlineMode": @"1",
                @"graphicsProjectedTextures": @"1",
                @"graphicsViewDistance": @"5",
                @"graphicsEnvironmentDetail": @"5",
                @"graphicsGroundClutter": @"5",
                @"MSAAQuality": @"0",
                @"ffxAntiAliasingMode": @"4",
                @"GxMaxFrameLatency": @"3",
                @"useMaxFPS": @"0",
                @"maxFPS": @"120",
                @"useMaxFPSBk": @"1",
                @"maxFPSBk": @"30",
            };
        });
        return foreverDefaults;
    }
    static NSDictionary<NSString *, NSString *> *defaults;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        defaults = @{
            @"graphicsQuality": @"6",
            @"RenderScale": @"1.0",
            @"ResampleQuality": @"3",
            @"ResampleSharpness": @"0.2",
            @"textureFilteringMode": @"5",
            @"graphicsShadowQuality": @"3",
            @"shadowRt": @"0",
            @"graphicsLightMode": @"2",
            @"giQuality": @"1",
            @"graphicsLiquidDetail": @"2",
            @"graphicsPBRLiquidDetail": @"1",
            @"graphicsParticleDensity": @"4",
            @"graphicsSpellDensity": @"1",
            @"graphicsSSAO": @"3",
            @"graphicsDepthEffects": @"2",
            @"graphicsComputeEffects": @"2",
            @"graphicsOutlineMode": @"1",
            @"graphicsProjectedTextures": @"1",
            @"graphicsViewDistance": @"6",
            @"graphicsEnvironmentDetail": @"6",
            @"graphicsGroundClutter": @"6",
            @"MSAAQuality": @"0",
            @"ffxAntiAliasingMode": @"4",
            @"GxMaxFrameLatency": @"3",
            @"useMaxFPS": @"0",
            @"maxFPS": @"100",
            @"useMaxFPSBk": @"1",
            @"maxFPSBk": @"30",
        };
    });
    return defaults;
}

// ---- line-preserving parser and rewriter

@interface SPConfigLine : NSObject
@property (nonatomic, copy) NSString *content;
@property (nonatomic, copy) NSString *eol;
@end

@implementation SPConfigLine
@end

static BOOL is_hspace(unichar c) { return c == ' ' || c == '\t'; }

static BOOL is_ident_char(unichar c) {
    return (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '_';
}

static BOOL is_safe_value(NSString *value) {
    if (![value isKindOfClass:NSString.class] || !value.length || value.length > max_value_length) return NO;
    for (NSUInteger i = 0; i < value.length; i++) {
        unichar c = [value characterAtIndex:i];
        BOOL ok = (c >= '0' && c <= '9') || (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') ||
                  c == '.' || c == '_' || c == ',' || c == '-';
        if (!ok) return NO;
    }
    return YES;
}

static NSMutableArray<SPConfigLine *> *split_lines(NSString *_Nullable text, NSUInteger *bomCountOut, NSString **preferredEOL) {
    NSMutableArray<SPConfigLine *> *lines = [NSMutableArray array];
    *bomCountOut = 0;
    NSString *pref = nil;
    if (!text.length) {
        *preferredEOL = @"\n";
        return lines;
    }
    NSUInteger len = text.length;
    NSUInteger i = 0;
    while (i < len && [text characterAtIndex:i] == 0xFEFF) {
        (*bomCountOut)++;
        i++;
    }
    while (i < len) {
        NSUInteger start = i;
        while (i < len) {
            unichar c = [text characterAtIndex:i];
            if (c == '\r' || c == '\n') break;
            i++;
        }
        NSString *content = [text substringWithRange:NSMakeRange(start, i - start)];
        NSString *eol = @"";
        if (i < len) {
            unichar c = [text characterAtIndex:i];
            if (c == '\r' && i + 1 < len && [text characterAtIndex:i + 1] == '\n') {
                eol = @"\r\n";
                i += 2;
            } else if (c == '\n') {
                eol = @"\n";
                i += 1;
            } else {
                eol = @"\r";
                i += 1;
            }
            if (!pref) pref = eol;
        }
        SPConfigLine *line = [SPConfigLine new];
        line.content = content;
        line.eol = eol;
        [lines addObject:line];
    }
    *preferredEOL = pref ?: @"\n";
    return lines;
}

// Parses a SET <cvar> "<value>" (or unquoted single-token SET <cvar> <value>) line ONLY when <cvar>
// is in the explicit allowlist. Non-allowlisted CVars return NO before their values are ever read.
static BOOL parse_allowlisted_line(NSString *content,
                                   NSString *_Nullable *_Nullable indentOut,
                                   NSString *_Nullable *_Nullable canonicalKeyOut,
                                   NSString *_Nullable *_Nullable valueOut) {
    NSUInteger len = content.length;
    NSUInteger i = 0;
    while (i < len && is_hspace([content characterAtIndex:i])) i++;
    NSUInteger indentEnd = i;
    if (len - i < 4) return NO;
    unichar c0 = [content characterAtIndex:i];
    unichar c1 = [content characterAtIndex:i + 1];
    unichar c2 = [content characterAtIndex:i + 2];
    if (!((c0 == 'S' || c0 == 's') && (c1 == 'E' || c1 == 'e') && (c2 == 'T' || c2 == 't'))) return NO;
    i += 3;
    if (i >= len || !is_hspace([content characterAtIndex:i])) return NO;
    while (i < len && is_hspace([content characterAtIndex:i])) i++;
    NSUInteger keyStart = i;
    while (i < len && is_ident_char([content characterAtIndex:i])) i++;
    NSUInteger keyEnd = i;
    if (keyEnd == keyStart || i >= len || !is_hspace([content characterAtIndex:i])) return NO;

    // Privacy gate: reject every non-allowlisted CVar before inspecting the value portion of the line.
    NSString *rawKey = [content substringWithRange:NSMakeRange(keyStart, keyEnd - keyStart)];
    NSString *canonical = canonical_cvar_name(rawKey);
    if (!canonical) return NO;

    while (i < len && is_hspace([content characterAtIndex:i])) i++;
    if (i >= len) return NO;

    NSString *value = nil;
    if ([content characterAtIndex:i] == '"') {
        NSUInteger valStart = i + 1;
        i = valStart;
        while (i < len && [content characterAtIndex:i] != '"') i++;
        if (i >= len) return NO;  // unterminated quote
        value = [content substringWithRange:NSMakeRange(valStart, i - valStart)];
        i++;  // consume closing quote
        while (i < len && is_hspace([content characterAtIndex:i])) i++;
        if (i != len) return NO;  // trailing unexpected tokens
    } else {
        NSUInteger valStart = i;
        while (i < len) {
            unichar c = [content characterAtIndex:i];
            if (is_hspace(c) || c == '"') break;
            i++;
        }
        if (i == valStart) return NO;
        value = [content substringWithRange:NSMakeRange(valStart, i - valStart)];
        while (i < len && is_hspace([content characterAtIndex:i])) i++;
        if (i != len) return NO;
    }

    if (indentOut) *indentOut = [content substringToIndex:indentEnd];
    if (canonicalKeyOut) *canonicalKeyOut = canonical;
    if (valueOut) *valueOut = value;
    return YES;
}

NSDictionary<NSString *, NSString *> *sp_config_parse_managed(NSString *text) {
    NSUInteger bomCount = 0;
    NSString *prefEOL = nil;
    NSArray<SPConfigLine *> *lines = split_lines(text, &bomCount, &prefEOL);
    NSMutableDictionary<NSString *, NSString *> *out = [NSMutableDictionary dictionary];
    for (SPConfigLine *line in lines) {
        NSString *key = nil, *value = nil;
        if (parse_allowlisted_line(line.content, NULL, &key, &value)) {
            out[key] = value;  // last matching line wins, matching WoW's Config.wtf semantics
        }
    }
    return [out copy];
}

static BOOL gamepad_enabled_from_managed(NSDictionary<NSString *, NSString *> *managed, NSString *_Nullable flavor) {
    NSString *val = managed[@"GamePadEnable"];
    if (!val) return is_forever_flavor(flavor);
    return [val isEqualToString:@"1"];
}

BOOL sp_config_gamepad_enabled_in_text(NSString *text) {
    return gamepad_enabled_from_managed(sp_config_parse_managed(text), nil);
}

BOOL sp_config_gamepad_enabled_in_text_for_flavor(NSString *text, NSString *flavor) {
    return gamepad_enabled_from_managed(sp_config_parse_managed(text), flavor);
}

static BOOL fast_loading_from_managed(NSDictionary<NSString *, NSString *> *managed) {
    NSString *val = managed[@"worldPreloadNonCritical"];
    return val != nil && [val isEqualToString:@"0"];
}

static BOOL ipv6_enabled_from_managed(NSDictionary<NSString *, NSString *> *managed) {
    NSString *val = managed[@"useIPv6"];
    return val != nil && [val isEqualToString:@"1"];
}

BOOL sp_config_fast_loading_in_text(NSString *text) {
    return fast_loading_from_managed(sp_config_parse_managed(text));
}

BOOL sp_config_ipv6_enabled_in_text(NSString *text) {
    return ipv6_enabled_from_managed(sp_config_parse_managed(text));
}

// Strict C-locale positive decimal parser (digits with at most one '.'); rejects whitespace, signs,
// exponents, hex floats, NaN, Inf, and trailing garbage.
static BOOL parse_strict_decimal(NSString *s, double *out) {
    if (!s.length || s.length > 32) return NO;
    char buf[40];
    BOOL sawDigit = NO, sawDot = NO;
    for (NSUInteger i = 0; i < s.length; i++) {
        unichar c = [s characterAtIndex:i];
        if (c >= '0' && c <= '9') {
            sawDigit = YES;
        } else if (c == '.' && !sawDot) {
            sawDot = YES;
        } else {
            return NO;
        }
        buf[i] = (char)c;
    }
    if (!sawDigit) return NO;
    buf[s.length] = '\0';
    char *end = NULL;
    errno = 0;
    double v = strtod_l(buf, &end, NULL);
    if (errno != 0 || end != buf + s.length || !isfinite(v)) return NO;
    *out = v;
    return YES;
}

static BOOL decimal_strings_equal(NSString *a, NSString *b) {
    double av = 0, bv = 0;
    if (!parse_strict_decimal(a, &av) || !parse_strict_decimal(b, &bv)) return NO;
    return fabs(av - bv) < 1e-4;
}

// Matches MSAAQuality in either plain numeric ("0", "1", "1.000000") or WoW's "<msaa>,<coverage>"
// form when coverage is 0 ("0,0", "1,0"). Rejects non-zero coverage modes like "1,1".
static BOOL msaa_value_matches(NSString *have, NSString *want) {
    NSRange comma = [have rangeOfString:@","];
    if (comma.location == NSNotFound) {
        return decimal_strings_equal(have, want);
    }
    NSString *primary = [have substringToIndex:comma.location];
    NSString *coverage = [have substringFromIndex:NSMaxRange(comma)];
    double covVal = -1;
    if (!parse_strict_decimal(coverage, &covVal) || fabs(covVal) >= 1e-4) return NO;
    return decimal_strings_equal(primary, want);
}

static BOOL upscaling_active_in_managed(NSDictionary<NSString *, NSString *> *managed) {
    NSString *rs = managed[@"RenderScale"];
    if (!rs || !decimal_strings_equal(rs, SPConfigUpscalingRenderScale)) return NO;
    NSString *rq = managed[@"ResampleQuality"];
    if (rq && !decimal_strings_equal(rq, SPConfigUpscalingResampleQuality)) return NO;
    return YES;
}

static BOOL preset_allows_upscaling_overlay(SPGraphicsPreset preset) {
    NSString *rs = sp_config_preset_cvars(preset)[@"RenderScale"];
    double v = 0;
    return rs && parse_strict_decimal(rs, &v) && v > SPConfigUpscalingScaleValue + 1e-4;
}

static BOOL managed_matches_preset(NSDictionary<NSString *, NSString *> *managed,
                                   SPGraphicsPreset preset,
                                   NSString *_Nullable flavor) {
    NSDictionary<NSString *, NSString *> *expected = sp_config_preset_cvars(preset);
    if (!expected.count) return NO;
    NSDictionary<NSString *, NSString *> *defaults = wow_cvar_defaults_for_flavor(flavor);
    BOOL classic = is_classic_flavor(flavor);
    BOOL forever = is_forever_flavor(flavor);
    BOOL withUpscaling = preset_allows_upscaling_overlay(preset) && upscaling_active_in_managed(managed);
    NSUInteger explicitMatches = 0;
    NSUInteger nonUpscalingMatches = 0;

    for (NSString *key in sp_config_graphics_cvars()) {
        NSString *want = expected[key];
        NSString *have = managed[key];
        BOOL isUpscalingKey = [key isEqualToString:@"RenderScale"] ||
                              [key isEqualToString:@"ResampleQuality"] ||
                              [key isEqualToString:@"ResampleSharpness"];

        if (withUpscaling && isUpscalingKey) {
            if ([key isEqualToString:@"RenderScale"]) {
                // Already verified by upscaling_active_in_managed().
                explicitMatches++;
                continue;
            }
            if ([key isEqualToString:@"ResampleQuality"]) {
                if (have) explicitMatches++;
                continue;
            }
            // ResampleSharpness: accept either our tuned Upscaling value (0.5) or the preset's
            // own value / compiled-in default (0.2, in case 85% was set in the game directly).
            if (!have) {
                NSString *defVal = defaults[key];
                if (defVal && decimal_strings_equal(want, defVal)) continue;
                return NO;
            }
            if (!decimal_strings_equal(have, SPConfigUpscalingResampleSharpness) &&
                !decimal_strings_equal(have, want)) {
                return NO;
            }
            explicitMatches++;
            continue;
        }

        if (!have) {
            // Classic-engine flavors strip graphicsViewDistance, shadowRt, and Forever-only CVars;
            // Retail/generic builds strip Forever-only CVars (giQuality, graphicsLightMode,
            // graphicsPBRLiquidDetail) on save.
            if (classic && is_classic_stripped_cvar(key)) continue;
            if (!forever && is_forever_only_cvar(key)) continue;
            // WoW omits CVars whose value equals the client's compiled-in default on save.
            NSString *defVal = defaults[key];
            if (defVal && decimal_strings_equal(want, defVal)) continue;
            return NO;
        }
        if ([key isEqualToString:@"MSAAQuality"]) {
            if (!msaa_value_matches(have, want)) return NO;
        } else {
            if (!decimal_strings_equal(have, want)) return NO;
        }
        explicitMatches++;
        if (!isUpscalingKey) nonUpscalingMatches++;
    }
    return withUpscaling ? (nonUpscalingMatches > 0) : (explicitMatches > 0);
}

static SPGraphicsPreset detect_preset_from_managed(NSDictionary<NSString *, NSString *> *managed,
                                                   NSString *_Nullable flavor) {
    static const SPGraphicsPreset candidates[] = {
        SPGraphicsPresetBattery,
        SPGraphicsPresetEndurance,
        SPGraphicsPresetBalanced,
        SPGraphicsPresetHigh,
    };
    for (size_t i = 0; i < sizeof(candidates) / sizeof(candidates[0]); i++) {
        if (managed_matches_preset(managed, candidates[i], flavor)) return candidates[i];
    }
    return SPGraphicsPresetCustom;
}

static SPUpscalingStatus detect_upscaling_from_managed(NSDictionary<NSString *, NSString *> *managed,
                                                       NSString *_Nullable flavor,
                                                       double *_Nullable effectiveScaleOut) {
    NSString *rs = managed[@"RenderScale"];
    double scale = 1.0;
    if (rs) {
        double parsed = 0.0;
        if (parse_strict_decimal(rs, &parsed) && parsed > 0.0) {
            scale = parsed;
        } else {
            scale = -1.0;
        }
    }
    if (effectiveScaleOut) *effectiveScaleOut = scale;

    SPGraphicsPreset preset = detect_preset_from_managed(managed, flavor);
    if (preset == SPGraphicsPresetEndurance || preset == SPGraphicsPresetBattery) {
        return SPUpscalingStatusLowerPreset;
    }
    if (scale < 0.0) {
        return SPUpscalingStatusOff;
    }
    if (fabs(scale - SPConfigUpscalingScaleValue) < 1e-4) {
        NSString *rq = managed[@"ResampleQuality"];
        if (!rq || decimal_strings_equal(rq, SPConfigUpscalingResampleQuality)) {
            return SPUpscalingStatusOn;
        }
        return SPUpscalingStatusCustomInGame;
    }
    if (scale < SPConfigUpscalingScaleValue - 1e-4) {
        return SPUpscalingStatusLowerInGame;
    }
    if (fabs(scale - 1.0) >= 1e-4) {
        return SPUpscalingStatusCustomInGame;
    }
    return SPUpscalingStatusOff;
}

SPGraphicsPreset sp_config_detect_preset_in_text(NSString *text) {
    return detect_preset_from_managed(sp_config_parse_managed(text), nil);
}

SPGraphicsPreset sp_config_detect_preset_in_text_for_flavor(NSString *text, NSString *flavor) {
    return detect_preset_from_managed(sp_config_parse_managed(text), flavor);
}

SPUpscalingStatus sp_config_detect_upscaling_in_text_for_flavor(NSString *text,
                                                                NSString *flavor,
                                                                double *effectiveScaleOut) {
    return detect_upscaling_from_managed(sp_config_parse_managed(text), flavor, effectiveScaleOut);
}

NSString *sp_config_upscaling_note(SPUpscalingStatus status,
                                   SPGraphicsPreset preset,
                                   double effectiveScale) {
    switch (status) {
        case SPUpscalingStatusOn:
            return @"85% render scale (FSR 1.0)";
        case SPUpscalingStatusLowerPreset: {
            NSInteger pct = (NSInteger)llround(effectiveScale * 100.0);
            return [NSString stringWithFormat:@"%@ already uses %ld%% scale",
                                              sp_graphics_preset_name(preset), (long)pct];
        }
        case SPUpscalingStatusLowerInGame: {
            NSInteger pct = (NSInteger)llround(effectiveScale * 100.0);
            return [NSString stringWithFormat:@"Set to %ld%% in the game (below 85%%)", (long)pct];
        }
        case SPUpscalingStatusCustomInGame: {
            if (fabs(effectiveScale - SPConfigUpscalingScaleValue) < 1e-4) {
                return @"Set to 85% without FSR in the game";
            }
            NSInteger pct = (NSInteger)llround(effectiveScale * 100.0);
            return [NSString stringWithFormat:@"Set to %ld%% in the game", (long)pct];
        }
        case SPUpscalingStatusOff:
        default:
            return nil;
    }
}

static NSDictionary<NSString *, NSString *> *_Nullable validate_updates(NSDictionary<NSString *, NSString *> *updates,
                                                                        NSString **problem) {
    NSMutableDictionary<NSString *, NSString *> *normalized = [NSMutableDictionary dictionaryWithCapacity:updates.count];
    for (id rawKey in updates) {
        if (![rawKey isKindOfClass:NSString.class]) {
            if (problem) *problem = @"config update rejected: invalid CVar key";
            return nil;
        }
        NSString *canonical = canonical_cvar_name((NSString *)rawKey);
        if (!canonical) {
            if (problem) *problem = @"config update rejected: non-allowlisted CVar";
            return nil;
        }
        id rawVal = updates[rawKey];
        if (![rawVal isKindOfClass:NSString.class] || !is_safe_value((NSString *)rawVal)) {
            if (problem) *problem = @"config update rejected: invalid CVar value";
            return nil;
        }
        NSString *existing = normalized[canonical];
        if (existing && ![existing isEqualToString:(NSString *)rawVal]) {
            if (problem) *problem = @"config update rejected: conflicting duplicate CVar key";
            return nil;
        }
        normalized[canonical] = (NSString *)rawVal;
    }
    return [normalized copy];
}

static NSSet<NSString *> *_Nullable validate_removals(NSArray<NSString *> *_Nullable removals,
                                                      NSDictionary<NSString *, NSString *> *normalizedUpdates,
                                                      NSString **problem) {
    NSMutableSet<NSString *> *normalized = [NSMutableSet setWithCapacity:removals.count];
    for (id rawKey in removals ?: @[]) {
        if (![rawKey isKindOfClass:NSString.class]) {
            if (problem) *problem = @"config removal rejected: invalid CVar key";
            return nil;
        }
        NSString *canonical = canonical_cvar_name((NSString *)rawKey);
        if (!canonical) {
            if (problem) *problem = @"config removal rejected: non-allowlisted CVar";
            return nil;
        }
        if (normalizedUpdates[canonical]) {
            if (problem) *problem = @"config update rejected: CVar listed in both updates and removals";
            return nil;
        }
        [normalized addObject:canonical];
    }
    return [normalized copy];
}

NSString *sp_config_apply_updates_and_removals(NSString *text,
                                               NSDictionary<NSString *, NSString *> *updates,
                                               NSArray<NSString *> *removals,
                                               NSArray<NSString *> *order,
                                               NSString **problem) {
    if (problem) *problem = nil;
    NSDictionary<NSString *, NSString *> *normalized = validate_updates(updates ?: @{}, problem);
    if (!normalized) return nil;
    NSSet<NSString *> *removeSet = validate_removals(removals, normalized, problem);
    if (!removeSet) return nil;

    if (!normalized.count && !removeSet.count) return text ?: @"";

    NSUInteger bomCount = 0;
    NSString *prefEOL = nil;
    NSMutableArray<SPConfigLine *> *lines = split_lines(text, &bomCount, &prefEOL);
    NSMutableArray<SPConfigLine *> *outLines = [NSMutableArray arrayWithCapacity:lines.count + normalized.count];
    NSMutableSet<NSString *> *replaced = [NSMutableSet set];

    for (SPConfigLine *line in lines) {
        NSString *indent = nil, *canonKey = nil;
        if (parse_allowlisted_line(line.content, &indent, &canonKey, NULL)) {
            if ([removeSet containsObject:canonKey]) {
                continue;
            }
            if (normalized[canonKey]) {
                if (![replaced containsObject:canonKey]) {
                    SPConfigLine *updated = [SPConfigLine new];
                    updated.content = [NSString stringWithFormat:@"%@SET %@ \"%@\"", indent ?: @"", canonKey, normalized[canonKey]];
                    updated.eol = line.eol;
                    [outLines addObject:updated];
                    [replaced addObject:canonKey];
                }
                // Later duplicate lines for an actively updated CVar are dropped so they can't override it.
                continue;
            }
        }
        [outLines addObject:line];
    }

    // Collect keys that were not present in the file, honoring `order` then sorted remaining keys.
    NSMutableArray<NSString *> *toAppend = [NSMutableArray array];
    NSMutableSet<NSString *> *queued = [NSMutableSet set];
    for (NSString *raw in order ?: @[]) {
        NSString *canon = canonical_cvar_name(raw);
        if (canon && normalized[canon] && ![replaced containsObject:canon] && ![queued containsObject:canon]) {
            [toAppend addObject:canon];
            [queued addObject:canon];
        }
    }
    NSArray<NSString *> *remaining = [normalized.allKeys sortedArrayUsingSelector:@selector(compare:)];
    for (NSString *canon in remaining) {
        if (![replaced containsObject:canon] && ![queued containsObject:canon]) {
            [toAppend addObject:canon];
            [queued addObject:canon];
        }
    }

    if (toAppend.count) {
        if (outLines.count && !outLines.lastObject.eol.length) {
            outLines.lastObject.eol = prefEOL;
        }
        for (NSString *canon in toAppend) {
            SPConfigLine *added = [SPConfigLine new];
            added.content = [NSString stringWithFormat:@"SET %@ \"%@\"", canon, normalized[canon]];
            added.eol = prefEOL;
            [outLines addObject:added];
        }
    }

    NSMutableString *result = [NSMutableString stringWithCapacity:(text.length + toAppend.count * 32 + 1)];
    for (NSUInteger b = 0; b < bomCount; b++) [result appendString:@"\uFEFF"];
    for (SPConfigLine *line in outLines) {
        [result appendString:line.content];
        [result appendString:line.eol];
    }
    return [result copy];
}

NSString *sp_config_apply_updates(NSString *text,
                                  NSDictionary<NSString *, NSString *> *updates,
                                  NSArray<NSString *> *order,
                                  NSString **problem) {
    return sp_config_apply_updates_and_removals(text, updates, nil, order, problem);
}

// ---- symlink-refusing directory & atomic file I/O

static NSLock *config_write_lock(void) {
    static NSLock *lock;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ lock = [NSLock new]; });
    return lock;
}

static BOOL flavor_name_ok(NSString *flavor) {
    if (![flavor isKindOfClass:NSString.class] || !flavor.length || flavor.length > 32) return NO;
    for (NSUInteger i = 0; i < flavor.length; i++) {
        unichar c = [flavor characterAtIndex:i];
        BOOL ok = (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '_';
        if (!ok) return NO;
    }
    return YES;
}

// Rejects any raw "/" segment equal to "." or ".." so callers cannot bypass O_NOFOLLOW via
// trailing "/." (e.g. "/tmp/symlink_wtf/./Config.wtf" or "/tmp/DocsLink/.").
static BOOL path_has_dot_segments(NSString *path) {
    for (NSString *segment in [path componentsSeparatedByString:@"/"]) {
        if ([segment isEqualToString:@"."] || [segment isEqualToString:@".."]) return YES;
    }
    return NO;
}

static NSString *strip_trailing_slashes(NSString *path) {
    NSUInteger len = path.length;
    while (len > 1 && [path characterAtIndex:len - 1] == '/') len--;
    return len == path.length ? path : [path substringToIndex:len];
}

static BOOL split_config_path(NSString *path, NSString **dirOut, NSString **fileOut, NSString **problem) {
    if (![path isKindOfClass:NSString.class] || !path.length) {
        if (problem) *problem = @"empty Config.wtf path";
        return NO;
    }
    if ([path rangeOfString:@"\0"].location != NSNotFound || path_has_dot_segments(path)) {
        if (problem) *problem = @"invalid Config.wtf path";
        return NO;
    }
    if ([path hasSuffix:@"/"]) {
        if (problem) *problem = @"Config.wtf path names a directory";
        return NO;
    }
    NSString *file = path.lastPathComponent;
    NSString *dir = strip_trailing_slashes(path.stringByDeletingLastPathComponent);
    if (!file.length || [file isEqualToString:@"/"] || !dir.length) {
        if (problem) *problem = @"invalid Config.wtf path";
        return NO;
    }
    *dirOut = dir;
    *fileOut = file;
    return YES;
}

// Opens an existing directory via O_NOFOLLOW, or recursively creates missing trailing directories via
// mkdirat + openat(..., O_NOFOLLOW) so symlinks are never traversed when creating WTF/.
static int ensure_dir_nofollow(NSString *rawDir, NSUInteger depth, NSString **problem) {
    if (depth > max_dir_depth) {
        if (problem) *problem = @"directory nesting too deep";
        return -1;
    }
    NSString *dir = strip_trailing_slashes(rawDir);
    if (!dir.length || path_has_dot_segments(dir)) {
        if (problem) *problem = @"invalid parent directory path";
        return -1;
    }
    const char *p = dir.fileSystemRepresentation;
    int fd = open(p, O_RDONLY | O_DIRECTORY | O_NOFOLLOW);
    if (fd >= 0) return fd;
    if (errno == ELOOP) {
        if (problem) *problem = @"refused symbolic link directory";
        return -1;
    }
    if (errno == ENOTDIR) {
        if (problem) *problem = @"parent path is not a directory";
        return -1;
    }
    if (errno != ENOENT) {
        if (problem) *problem = [NSString stringWithFormat:@"couldn't open directory (errno %d)", errno];
        return -1;
    }
    NSString *parent = dir.stringByDeletingLastPathComponent;
    NSString *leaf = dir.lastPathComponent;
    if (!parent.length || [parent isEqualToString:dir] || !leaf.length || [leaf isEqualToString:@"/"]) {
        if (problem) *problem = @"invalid parent directory path";
        return -1;
    }
    int parentfd = ensure_dir_nofollow(parent, depth + 1, problem);
    if (parentfd < 0) return -1;
    if (mkdirat(parentfd, leaf.fileSystemRepresentation, 0755) != 0 && errno != EEXIST) {
        int e = errno;
        close(parentfd);
        if (problem) *problem = [NSString stringWithFormat:@"couldn't create directory (errno %d)", e];
        return -1;
    }
    int childfd = openat(parentfd, leaf.fileSystemRepresentation, O_RDONLY | O_DIRECTORY | O_NOFOLLOW);
    int e = (childfd < 0) ? errno : 0;
    close(parentfd);
    if (childfd < 0) {
        if (problem) {
            if (e == ELOOP) *problem = @"refused symbolic link directory";
            else if (e == ENOTDIR) *problem = @"parent path is not a directory";
            else *problem = [NSString stringWithFormat:@"couldn't open directory (errno %d)", e];
        }
        return -1;
    }
    return childfd;
}

// Opens <documentsDir>/_<flavor>_/WTF step-by-step via O_NOFOLLOW.
// Returns >= 0 fd on success, -2 when missing and !create (not an error), -1 on failure (*problem set).
static int open_flavor_wtf_dir(NSString *documentsDir, NSString *flavor, BOOL create, NSString **problem) {
    if (![documentsDir isKindOfClass:NSString.class] || !documentsDir.length ||
        [documentsDir rangeOfString:@"\0"].location != NSNotFound || path_has_dot_segments(documentsDir)) {
        if (problem) *problem = @"invalid Documents directory";
        return -1;
    }
    if (!flavor_name_ok(flavor)) {
        if (problem) *problem = @"invalid game flavor";
        return -1;
    }
    NSString *cleanDocs = strip_trailing_slashes(documentsDir);
    int rootfd = create
        ? ensure_dir_nofollow(cleanDocs, 0, problem)
        : open(cleanDocs.fileSystemRepresentation, O_RDONLY | O_DIRECTORY | O_NOFOLLOW);
    if (rootfd < 0) {
        if (!create && errno == ENOENT) return -2;
        if (!create && problem && !*problem) {
            if (errno == ELOOP) *problem = @"Documents folder is a symbolic link";
            else if (errno == ENOTDIR) *problem = @"Documents path is not a directory";
            else *problem = [NSString stringWithFormat:@"couldn't open Documents folder (errno %d)", errno];
        }
        return -1;
    }

    NSArray<NSString *> *steps = @[[NSString stringWithFormat:@"_%@_", flavor], @"WTF"];
    int curfd = rootfd;
    for (NSUInteger s = 0; s < steps.count; s++) {
        const char *name = steps[s].fileSystemRepresentation;
        int nextfd = openat(curfd, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW);
        if (nextfd < 0 && errno == ENOENT) {
            if (!create) {
                close(curfd);
                return -2;
            }
            if (mkdirat(curfd, name, 0755) != 0 && errno != EEXIST) {
                int e = errno;
                close(curfd);
                if (problem) *problem = [NSString stringWithFormat:@"couldn't create %s folder (errno %d)", s == 0 ? "game" : "WTF", e];
                return -1;
            }
            nextfd = openat(curfd, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW);
        }
        int e = (nextfd < 0) ? errno : 0;
        close(curfd);
        if (nextfd < 0) {
            if (problem) {
                if (e == ELOOP) *problem = (s == 0) ? @"game folder is a symbolic link" : @"WTF folder is a symbolic link";
                else if (e == ENOTDIR) *problem = (s == 0) ? @"game folder path is not a directory" : @"WTF path is not a directory";
                else *problem = [NSString stringWithFormat:@"couldn't open %s folder (errno %d)", s == 0 ? "game" : "WTF", e];
            }
            return -1;
        }
        curfd = nextfd;
    }
    return curfd;
}

// Reads a regular Config.wtf file relative to `dirfd` without following symlinks.
// Returns 1 if read (*dataOut and *statOut populated), 0 if ENOENT, -1 on error (*problem set).
static int read_regular_at(int dirfd, const char *fileName, NSData **dataOut, struct stat *statOut, NSString **problem) {
    *dataOut = nil;
    int fd = openat(dirfd, fileName, O_RDONLY | O_NOFOLLOW | O_NONBLOCK);
    if (fd < 0) {
        if (errno == ENOENT) return 0;
        if (problem) {
            if (errno == ELOOP) *problem = @"Config.wtf is a symbolic link";
            else *problem = [NSString stringWithFormat:@"couldn't open Config.wtf (errno %d)", errno];
        }
        return -1;
    }
    struct stat st;
    if (fstat(fd, &st) != 0) {
        int e = errno;
        close(fd);
        if (problem) *problem = [NSString stringWithFormat:@"couldn't inspect Config.wtf (errno %d)", e];
        return -1;
    }
    if (!S_ISREG(st.st_mode)) {
        close(fd);
        if (problem) *problem = @"Config.wtf is not a regular file";
        return -1;
    }
    if (st.st_size < 0 || (uint64_t)st.st_size > SPConfigMaxFileBytes) {
        close(fd);
        if (problem) *problem = @"Config.wtf exceeds maximum supported size";
        return -1;
    }
    NSMutableData *buf = [NSMutableData dataWithCapacity:(NSUInteger)st.st_size];
    uint8_t chunk[4096];
    for (;;) {
        ssize_t n = read(fd, chunk, sizeof chunk);
        if (n < 0 && errno == EINTR) continue;
        if (n < 0) {
            int e = errno;
            close(fd);
            if (problem) *problem = [NSString stringWithFormat:@"couldn't read Config.wtf (errno %d)", e];
            return -1;
        }
        if (n == 0) break;
        if (buf.length + (NSUInteger)n > SPConfigMaxFileBytes) {
            close(fd);
            if (problem) *problem = @"Config.wtf exceeds maximum supported size";
            return -1;
        }
        if (memchr(chunk, '\0', (size_t)n) != NULL) {
            close(fd);
            if (problem) *problem = @"Config.wtf contains binary data";
            return -1;
        }
        [buf appendBytes:chunk length:(NSUInteger)n];
    }
    close(fd);
    *dataOut = [buf copy];
    if (statOut) *statOut = st;
    return 1;
}

// Decodes raw Config.wtf bytes while counting all leading raw UTF-8 BOM prefixes explicitly:
// Foundation's NSUTF8StringEncoding strips a leading EF BB BF on decode, so counting every
// leading prefix lets writes restore the exact BOM bytes on disk (including repeated BOMs).
// Falls back to ISO-8859-1 (bijective on 0x00..0xFF) for non-UTF-8 bytes in unrelated lines.
static NSString *decode_config_data(NSData *_Nullable data, NSUInteger *utf8BOMCountOut, NSStringEncoding *encodingOut) {
    *utf8BOMCountOut = 0;
    if (!data.length) {
        *encodingOut = NSUTF8StringEncoding;
        return @"";
    }
    const uint8_t *bytes = data.bytes;
    NSUInteger bomCount = 0;
    NSUInteger offset = 0;
    while (offset + 3 <= data.length &&
           bytes[offset] == 0xEF && bytes[offset + 1] == 0xBB && bytes[offset + 2] == 0xBF) {
        bomCount++;
        offset += 3;
    }
    NSData *body = (offset > 0)
        ? [data subdataWithRange:NSMakeRange(offset, data.length - offset)]
        : data;
    *utf8BOMCountOut = bomCount;
    NSString *utf8 = [[NSString alloc] initWithData:body encoding:NSUTF8StringEncoding];
    if (utf8) {
        *encodingOut = NSUTF8StringEncoding;
        return utf8;
    }
    *encodingOut = NSISOLatin1StringEncoding;
    return [[NSString alloc] initWithData:body encoding:NSISOLatin1StringEncoding] ?: @"";
}

static NSData *_Nullable encode_config_data(NSString *text, NSUInteger utf8BOMCount, NSStringEncoding encoding) {
    NSData *body = [text dataUsingEncoding:encoding];
    if (!body) return nil;
    if (utf8BOMCount == 0) return body;
    static const uint8_t bom[3] = { 0xEF, 0xBB, 0xBF };
    NSMutableData *out = [NSMutableData dataWithCapacity:body.length + utf8BOMCount * sizeof bom];
    for (NSUInteger i = 0; i < utf8BOMCount; i++) {
        [out appendBytes:bom length:sizeof bom];
    }
    [out appendData:body];
    return [out copy];
}

static BOOL stat_matches_snapshot(const struct stat *a, const struct stat *b) {
    return a->st_dev == b->st_dev &&
           a->st_ino == b->st_ino &&
           a->st_size == b->st_size &&
           a->st_mtimespec.tv_sec == b->st_mtimespec.tv_sec &&
           a->st_mtimespec.tv_nsec == b->st_mtimespec.tv_nsec &&
           a->st_ctimespec.tv_sec == b->st_ctimespec.tv_sec &&
           a->st_ctimespec.tv_nsec == b->st_ctimespec.tv_nsec;
}

// Atomically writes `bytes` to `fileName` inside `dirfd` via a sibling temp file + fsync +
// atomic renameatx_np(RENAME_EXCL) on creation, or best-effort pre-rename snapshot verification
// followed by renameat on update (POSIX renameat has no atomic CAS on an existing destination).
// Sets *conflictOut when a concurrent modification is detected so callers can re-read and retry.
static BOOL write_atomic_at(int dirfd,
                            const char *fileName,
                            NSData *bytes,
                            mode_t mode,
                            BOOL expectedExisting,
                            const struct stat *_Nullable expectedStat,
                            BOOL *conflictOut,
                            NSString **problem) {
    *conflictOut = NO;
    char tmpName[64];
    int tmpfd = -1;
    for (int attempt = 0; attempt < 16; attempt++) {
        uint8_t rnd[8];
        arc4random_buf(rnd, sizeof rnd);
        snprintf(tmpName, sizeof tmpName, ".Config.wtf.sp.%02x%02x%02x%02x%02x%02x%02x%02x",
                 rnd[0], rnd[1], rnd[2], rnd[3], rnd[4], rnd[5], rnd[6], rnd[7]);
        tmpfd = openat(dirfd, tmpName, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, mode);
        if (tmpfd >= 0 || errno != EEXIST) break;
    }
    if (tmpfd < 0) {
        if (problem) *problem = [NSString stringWithFormat:@"couldn't create temporary Config.wtf (errno %d)", errno];
        return NO;
    }

    const uint8_t *p = bytes.bytes;
    size_t left = bytes.length;
    int err = 0;
    BOOL ok = YES;
    while (left > 0) {
        ssize_t w = write(tmpfd, p, left);
        if (w < 0 && errno == EINTR) continue;
        if (w <= 0) {
            ok = NO;
            err = (w < 0 && errno) ? errno : EIO;
            break;
        }
        p += (size_t)w;
        left -= (size_t)w;
    }
    if (ok && fchmod(tmpfd, mode) != 0) {
        ok = NO;
        err = errno;
    }
    if (ok && fsync(tmpfd) != 0) {
        ok = NO;
        err = errno;
    }
    if (close(tmpfd) != 0 && ok) {
        ok = NO;
        err = errno;
    }
    if (!ok) {
        unlinkat(dirfd, tmpName, 0);
        if (problem) *problem = [NSString stringWithFormat:@"couldn't write Config.wtf (errno %d)", err];
        return NO;
    }

    if (!expectedExisting) {
        // Creating a missing Config.wtf: RENAME_EXCL atomically refuses to overwrite a file created
        // concurrently by another process (e.g. Files).
        if (renameatx_np(dirfd, tmpName, dirfd, fileName, RENAME_EXCL) != 0) {
            err = errno;
            unlinkat(dirfd, tmpName, 0);
            if (err == EEXIST) {
                *conflictOut = YES;
                return NO;
            }
            if (problem) *problem = [NSString stringWithFormat:@"couldn't create Config.wtf (errno %d)", err];
            return NO;
        }
    } else {
        struct stat curSt;
        if (fstatat(dirfd, fileName, &curSt, AT_SYMLINK_NOFOLLOW) != 0) {
            err = errno;
            unlinkat(dirfd, tmpName, 0);
            if (err == ENOENT) {
                *conflictOut = YES;
                return NO;
            }
            if (problem) *problem = [NSString stringWithFormat:@"couldn't inspect Config.wtf (errno %d)", err];
            return NO;
        }
        if (S_ISLNK(curSt.st_mode)) {
            unlinkat(dirfd, tmpName, 0);
            if (problem) *problem = @"Config.wtf is a symbolic link";
            return NO;
        }
        if (!S_ISREG(curSt.st_mode)) {
            unlinkat(dirfd, tmpName, 0);
            if (problem) *problem = @"Config.wtf is not a regular file";
            return NO;
        }
        if (!expectedStat || !stat_matches_snapshot(&curSt, expectedStat)) {
            unlinkat(dirfd, tmpName, 0);
            *conflictOut = YES;
            return NO;
        }
        if (renameat(dirfd, tmpName, dirfd, fileName) != 0) {
            err = errno;
            unlinkat(dirfd, tmpName, 0);
            if (problem) *problem = [NSString stringWithFormat:@"couldn't replace Config.wtf (errno %d)", err];
            return NO;
        }
    }

    // Best-effort directory fsync to persist the rename entry.
    (void)fsync(dirfd);
    return YES;
}

// Shared read-transform-commit transaction with conflict retry for both rooted and path-based APIs.
// `openDir(create, problem)` returns >= 0 fd, -2 when missing and !create, or -1 on error.
static BOOL run_config_transaction(int (^openDir)(BOOL create, NSString **problem),
                                   const char *fileName,
                                   NSString *_Nullable (^transform)(NSString *text, BOOL existed, BOOL *writeOut),
                                   NSString **problem) {
    NSLock *lock = config_write_lock();
    [lock lock];
    BOOL ok = NO;
    for (int attempt = 0; attempt < max_conflict_attempts; attempt++) {
        int dirfd = openDir(NO, problem);
        if (dirfd == -1) {
            ok = NO;
            break;
        }
        BOOL dirMissing = (dirfd == -2);
        NSData *existing = nil;
        struct stat origSt;
        memset(&origSt, 0, sizeof origSt);
        int rc = 0;
        if (!dirMissing) {
            rc = read_regular_at(dirfd, fileName, &existing, &origSt, problem);
            if (rc < 0) {
                close(dirfd);
                ok = NO;
                break;
            }
        }

        NSUInteger bomCount = 0;
        NSStringEncoding encoding = NSUTF8StringEncoding;
        NSString *text = decode_config_data(existing, &bomCount, &encoding);
        BOOL wantsWrite = NO;
        NSString *next = transform(text, rc == 1, &wantsWrite);
        if (!wantsWrite) {
            if (dirfd >= 0) close(dirfd);
            ok = (next != nil);
            if (!ok && problem && !*problem) *problem = @"config update aborted";
            break;
        }
        if (!next) {
            if (dirfd >= 0) close(dirfd);
            ok = NO;
            if (problem && !*problem) *problem = @"config update aborted";
            break;
        }

        NSData *outData = encode_config_data(next, bomCount, encoding);
        if (!outData) {
            if (dirfd >= 0) close(dirfd);
            if (problem) *problem = @"couldn't encode Config.wtf";
            ok = NO;
            break;
        }
        if (outData.length > SPConfigMaxFileBytes) {
            if (dirfd >= 0) close(dirfd);
            if (problem) *problem = @"Config.wtf exceeds maximum supported size";
            ok = NO;
            break;
        }
        // Avoid needless flash wear when the existing regular file is already byte-identical.
        if (rc == 1 && [existing isEqualToData:outData]) {
            close(dirfd);
            ok = YES;
            break;
        }

        if (dirMissing) {
            dirfd = openDir(YES, problem);
            if (dirfd < 0) {
                ok = NO;
                break;
            }
        }
        mode_t targetMode = (rc == 1) ? (((origSt.st_mode & 0666) | 0600)) : 0644;
        BOOL conflict = NO;
        if (write_atomic_at(dirfd, fileName, outData, targetMode, rc == 1, &origSt, &conflict, problem)) {
            close(dirfd);
            ok = YES;
            break;
        }
        close(dirfd);
        if (!conflict) {
            ok = NO;
            break;
        }
        if (attempt + 1 == max_conflict_attempts) {
            if (problem) *problem = @"Config.wtf changed while updating";
            ok = NO;
            break;
        }
        if (problem) *problem = nil;
    }
    [lock unlock];
    return ok;
}

// ---- public path-based file APIs

NSDictionary<NSString *, NSString *> *sp_config_read_managed_file(NSString *path, NSString **problem) {
    if (problem) *problem = nil;
    NSString *dir = nil, *file = nil;
    if (!split_config_path(path, &dir, &file, problem)) return nil;

    int dirfd = open(dir.fileSystemRepresentation, O_RDONLY | O_DIRECTORY | O_NOFOLLOW);
    if (dirfd < 0) {
        if (errno == ENOENT) return @{};
        if (problem) {
            if (errno == ELOOP) *problem = @"WTF folder is a symbolic link";
            else if (errno == ENOTDIR) *problem = @"parent path is not a directory";
            else *problem = [NSString stringWithFormat:@"couldn't open WTF folder (errno %d)", errno];
        }
        return nil;
    }
    NSData *data = nil;
    int rc = read_regular_at(dirfd, file.fileSystemRepresentation, &data, NULL, problem);
    close(dirfd);
    if (rc < 0) return nil;
    if (rc == 0) return @{};
    NSUInteger bomCount = 0;
    NSStringEncoding encoding = NSUTF8StringEncoding;
    NSString *text = decode_config_data(data, &bomCount, &encoding);
    return sp_config_parse_managed(text);
}

BOOL sp_config_read_gamepad_file(NSString *path, NSString **problem) {
    NSDictionary<NSString *, NSString *> *managed = sp_config_read_managed_file(path, problem);
    if (!managed) return NO;
    return gamepad_enabled_from_managed(managed, nil);
}

SPGraphicsPreset sp_config_read_preset_file(NSString *path, NSString **problem) {
    NSDictionary<NSString *, NSString *> *managed = sp_config_read_managed_file(path, problem);
    if (!managed) return SPGraphicsPresetCustom;
    return detect_preset_from_managed(managed, nil);
}

BOOL sp_config_update_file(NSString *path,
                           NSDictionary<NSString *, NSString *> *updates,
                           NSArray<NSString *> *order,
                           NSString **problem) {
    if (problem) *problem = nil;
    NSString *dir = nil, *file = nil;
    if (!split_config_path(path, &dir, &file, problem)) return NO;
    NSDictionary<NSString *, NSString *> *normalized = validate_updates(updates, problem);
    if (!normalized) return NO;
    if (!normalized.count) return YES;

    __block NSString *transformProblem = nil;
    BOOL ok = run_config_transaction(^int(BOOL create, NSString **p) {
        if (create) return ensure_dir_nofollow(dir, 0, p);
        int fd = open(dir.fileSystemRepresentation, O_RDONLY | O_DIRECTORY | O_NOFOLLOW);
        if (fd >= 0) return fd;
        if (errno == ENOENT) return -2;
        if (p) {
            if (errno == ELOOP) *p = @"refused symbolic link directory";
            else if (errno == ENOTDIR) *p = @"parent path is not a directory";
            else *p = [NSString stringWithFormat:@"couldn't open directory (errno %d)", errno];
        }
        return -1;
    }, file.fileSystemRepresentation, ^NSString *(NSString *text, BOOL existed, BOOL *writeOut) {
        (void)existed;
        *writeOut = YES;
        NSString *err = nil;
        NSString *res = sp_config_apply_updates(text, normalized, order, &err);
        if (!res) transformProblem = err;
        return res;
    }, problem);
    if (!ok && problem && !*problem && transformProblem) *problem = transformProblem;
    return ok;
}

BOOL sp_config_set_gamepad_file(NSString *path, BOOL enabled, NSString **problem) {
    return sp_config_update_file(path, @{@"GamePadEnable": enabled ? @"1" : @"0"}, @[@"GamePadEnable"], problem);
}

BOOL sp_config_apply_preset_file(NSString *path, SPGraphicsPreset preset, NSString **problem) {
    if (problem) *problem = nil;
    if (preset == SPGraphicsPresetCustom) return YES;
    NSDictionary<NSString *, NSString *> *cvars = sp_config_preset_cvars(preset);
    if (!cvars.count) {
        if (problem) *problem = @"unknown graphics preset";
        return NO;
    }
    return sp_config_update_file(path, cvars, sp_config_graphics_cvars(), problem);
}

// ---- root-anchored flavor APIs (for launcher.m)

NSDictionary<NSString *, NSString *> *sp_config_read_managed_in_root(NSString *documentsDir,
                                                                     NSString *flavor,
                                                                     NSString **problem) {
    if (problem) *problem = nil;
    int wtffd = open_flavor_wtf_dir(documentsDir, flavor, NO, problem);
    if (wtffd == -2) return @{};
    if (wtffd < 0) return nil;
    NSData *data = nil;
    int rc = read_regular_at(wtffd, "Config.wtf", &data, NULL, problem);
    close(wtffd);
    if (rc < 0) return nil;
    if (rc == 0) return @{};
    NSUInteger bomCount = 0;
    NSStringEncoding encoding = NSUTF8StringEncoding;
    NSString *text = decode_config_data(data, &bomCount, &encoding);
    return sp_config_parse_managed(text);
}

BOOL sp_config_read_state_in_root(NSString *documentsDir,
                                  NSString *flavor,
                                  BOOL *gamepadOut,
                                  SPGraphicsPreset *presetOut,
                                  NSString **problem) {
    *gamepadOut = NO;
    *presetOut = SPGraphicsPresetCustom;
    NSDictionary<NSString *, NSString *> *managed = sp_config_read_managed_in_root(documentsDir, flavor, problem);
    if (!managed) return NO;
    *gamepadOut = gamepad_enabled_from_managed(managed, flavor);
    *presetOut = detect_preset_from_managed(managed, flavor);
    return YES;
}

BOOL sp_config_read_upscaling_in_root(NSString *documentsDir,
                                      NSString *flavor,
                                      SPUpscalingStatus *statusOut,
                                      double *effectiveScaleOut,
                                      NSString **problem) {
    *statusOut = SPUpscalingStatusOff;
    if (effectiveScaleOut) *effectiveScaleOut = 1.0;
    NSDictionary<NSString *, NSString *> *managed = sp_config_read_managed_in_root(documentsDir, flavor, problem);
    if (!managed) return NO;
    *statusOut = detect_upscaling_from_managed(managed, flavor, effectiveScaleOut);
    return YES;
}

BOOL sp_config_transform_in_root(NSString *documentsDir,
                                 NSString *flavor,
                                 NSString *_Nullable (^transform)(NSString *text, BOOL existed, BOOL *writeOut),
                                 NSString **problem) {
    if (problem) *problem = nil;
    return run_config_transaction(^int(BOOL create, NSString **p) {
        return open_flavor_wtf_dir(documentsDir, flavor, create, p);
    }, "Config.wtf", transform, problem);
}

static BOOL update_in_root(NSString *documentsDir,
                           NSString *flavor,
                           NSDictionary<NSString *, NSString *> *updates,
                           NSArray<NSString *> *order,
                           NSString **problem) {
    if (problem) *problem = nil;
    NSDictionary<NSString *, NSString *> *normalized = validate_updates(updates, problem);
    if (!normalized) return NO;
    if (!normalized.count) return YES;
    __block NSString *transformProblem = nil;
    BOOL ok = sp_config_transform_in_root(documentsDir, flavor, ^NSString *(NSString *text, BOOL existed, BOOL *writeOut) {
        (void)existed;
        *writeOut = YES;
        NSString *err = nil;
        NSString *res = sp_config_apply_updates(text, normalized, order, &err);
        if (!res) transformProblem = err;
        return res;
    }, problem);
    if (!ok && problem && !*problem && transformProblem) *problem = transformProblem;
    return ok;
}

BOOL sp_config_set_gamepad_in_root(NSString *documentsDir, NSString *flavor, BOOL enabled, NSString **problem) {
    return update_in_root(documentsDir, flavor, @{@"GamePadEnable": enabled ? @"1" : @"0"}, @[@"GamePadEnable"], problem);
}

BOOL sp_config_apply_preset_in_root(NSString *documentsDir, NSString *flavor, SPGraphicsPreset preset, NSString **problem) {
    if (problem) *problem = nil;
    if (preset == SPGraphicsPresetCustom) return YES;
    NSDictionary<NSString *, NSString *> *cvars = sp_config_preset_cvars(preset);
    if (!cvars.count) {
        if (problem) *problem = @"unknown graphics preset";
        return NO;
    }
    return update_in_root(documentsDir, flavor, cvars, sp_config_graphics_cvars(), problem);
}

static NSDictionary<NSString *, NSString *> *snapshot_upscaling_backup(NSDictionary<NSString *, NSString *> *managed) {
    NSMutableDictionary<NSString *, NSString *> *backup = [NSMutableDictionary dictionaryWithCapacity:3];
    for (NSString *key in upscaling_cvar_keys()) {
        NSString *val = managed[key];
        backup[key] = (val && is_safe_value(val)) ? val : @"";
    }
    return [backup copy];
}

BOOL sp_config_apply_preset_preserving_upscaling_in_root(NSString *documentsDir,
                                                         NSString *flavor,
                                                         SPGraphicsPreset preset,
                                                         NSDictionary<NSString *, NSString *> **backupOut,
                                                         NSString **problem) {
    if (problem) *problem = nil;
    if (preset == SPGraphicsPresetCustom) {
        if (backupOut) *backupOut = nil;
        return YES;
    }
    NSDictionary<NSString *, NSString *> *baseCvars = sp_config_preset_cvars(preset);
    if (!baseCvars.count) {
        if (problem) *problem = @"unknown graphics preset";
        return NO;
    }
    BOOL allowsOverlay = preset_allows_upscaling_overlay(preset);
    __block NSDictionary<NSString *, NSString *> *nextBackup = nil;
    __block NSString *transformProblem = nil;
    BOOL ok = sp_config_transform_in_root(documentsDir, flavor, ^NSString *(NSString *text, BOOL existed, BOOL *writeOut) {
        NSDictionary<NSString *, NSString *> *managed = existed ? sp_config_parse_managed(text) : @{};
        BOOL keepUpscaling = allowsOverlay && (detect_upscaling_from_managed(managed, flavor, NULL) == SPUpscalingStatusOn);
        NSMutableDictionary<NSString *, NSString *> *updates = [baseCvars mutableCopy];
        if (keepUpscaling) {
            updates[@"RenderScale"] = SPConfigUpscalingRenderScale;
            updates[@"ResampleQuality"] = SPConfigUpscalingResampleQuality;
            updates[@"ResampleSharpness"] = SPConfigUpscalingResampleSharpness;
            nextBackup = @{
                @"RenderScale": baseCvars[@"RenderScale"] ?: @"1.0",
                @"ResampleQuality": baseCvars[@"ResampleQuality"] ?: @"3",
                @"ResampleSharpness": baseCvars[@"ResampleSharpness"] ?: @"0.2",
            };
        } else {
            nextBackup = nil;
        }
        *writeOut = YES;
        NSString *err = nil;
        NSString *res = sp_config_apply_updates(text, updates, sp_config_graphics_cvars(), &err);
        if (!res) transformProblem = err;
        return res;
    }, problem);
    if (!ok && problem && !*problem && transformProblem) *problem = transformProblem;
    if (ok && backupOut) *backupOut = nextBackup;
    return ok;
}

BOOL sp_config_set_upscaling_in_root(NSString *documentsDir,
                                     NSString *flavor,
                                     BOOL enabled,
                                     NSDictionary<NSString *, NSString *> *priorBackup,
                                     NSDictionary<NSString *, NSString *> **backupOut,
                                     NSString **problem) {
    if (problem) *problem = nil;
    __block NSDictionary<NSString *, NSString *> *nextBackup = nil;
    __block NSString *transformProblem = nil;

    BOOL ok = sp_config_transform_in_root(documentsDir, flavor, ^NSString *(NSString *text, BOOL existed, BOOL *writeOut) {
        NSDictionary<NSString *, NSString *> *managed = existed ? sp_config_parse_managed(text) : @{};
        SPUpscalingStatus status = detect_upscaling_from_managed(managed, flavor, NULL);

        if (enabled) {
            // Never raise the render scale of a preset (Cool 60 / Battery) or in-game choice that
            // already renders below 0.85.
            if (status == SPUpscalingStatusLowerPreset || status == SPUpscalingStatusLowerInGame) {
                nextBackup = nil;
                *writeOut = NO;
                return text;
            }
            if (status == SPUpscalingStatusOn) {
                NSString *curSharp = managed[@"ResampleSharpness"];
                if (curSharp && decimal_strings_equal(curSharp, SPConfigUpscalingResampleSharpness) &&
                    managed[@"ResampleQuality"] && decimal_strings_equal(managed[@"ResampleQuality"], SPConfigUpscalingResampleQuality)) {
                    nextBackup = priorBackup;
                    *writeOut = NO;
                    return text;
                }
                nextBackup = priorBackup ?: snapshot_upscaling_backup(managed);
            } else {
                nextBackup = snapshot_upscaling_backup(managed);
            }
            NSDictionary<NSString *, NSString *> *updates = @{
                @"RenderScale": SPConfigUpscalingRenderScale,
                @"ResampleQuality": SPConfigUpscalingResampleQuality,
                @"ResampleSharpness": SPConfigUpscalingResampleSharpness,
            };
            *writeOut = YES;
            NSString *err = nil;
            NSString *res = sp_config_apply_updates(text, updates, upscaling_cvar_keys(), &err);
            if (!res) transformProblem = err;
            return res;
        }

        // Turning OFF: if Config.wtf is not currently at Upscaling On (e.g., already Off, on a
        // lower-scale preset, or the player changed RenderScale in the game), leave Config.wtf
        // untouched so the player's choice wins.
        if (status != SPUpscalingStatusOn) {
            nextBackup = nil;
            *writeOut = NO;
            return text;
        }

        NSMutableDictionary<NSString *, NSString *> *updates = [NSMutableDictionary dictionary];
        NSMutableArray<NSString *> *removals = [NSMutableArray array];
        BOOL hasBackup = NO;
        if ([priorBackup isKindOfClass:NSDictionary.class]) {
            for (NSString *key in upscaling_cvar_keys()) {
                if (priorBackup[key] != nil) { hasBackup = YES; break; }
            }
        }
        if (hasBackup) {
            for (NSString *key in upscaling_cvar_keys()) {
                id raw = priorBackup[key];
                if ([raw isKindOfClass:NSString.class] && ((NSString *)raw).length > 0 && is_safe_value((NSString *)raw)) {
                    updates[key] = (NSString *)raw;
                } else {
                    [removals addObject:key];
                }
            }
        } else {
            SPGraphicsPreset preset = detect_preset_from_managed(managed, flavor);
            NSDictionary<NSString *, NSString *> *fallback = (preset == SPGraphicsPresetBalanced || preset == SPGraphicsPresetHigh)
                ? sp_config_preset_cvars(preset)
                : wow_cvar_defaults_for_flavor(flavor);
            for (NSString *key in upscaling_cvar_keys()) {
                updates[key] = fallback[key] ?: @"1.0";
            }
        }

        nextBackup = nil;
        *writeOut = YES;
        NSString *err = nil;
        NSString *res = sp_config_apply_updates_and_removals(text, updates, removals, upscaling_cvar_keys(), &err);
        if (!res) transformProblem = err;
        return res;
    }, problem);

    if (!ok && problem && !*problem && transformProblem) *problem = transformProblem;
    if (ok && backupOut) *backupOut = nextBackup;
    return ok;
}

BOOL sp_config_read_network_state_in_root(NSString *documentsDir,
                                          NSString *flavor,
                                          BOOL *fastLoadingOut,
                                          BOOL *ipv6Out,
                                          NSString **problem) {
    *fastLoadingOut = NO;
    *ipv6Out = NO;
    NSDictionary<NSString *, NSString *> *managed = sp_config_read_managed_in_root(documentsDir, flavor, problem);
    if (!managed) return NO;
    *fastLoadingOut = fast_loading_from_managed(managed);
    *ipv6Out = ipv6_enabled_from_managed(managed);
    return YES;
}

BOOL sp_config_set_fast_loading_in_root(NSString *documentsDir, NSString *flavor, BOOL enabled, NSString **problem) {
    return update_in_root(documentsDir, flavor,
                          @{@"worldPreloadNonCritical": enabled ? @"0" : @"2"},
                          @[@"worldPreloadNonCritical"], problem);
}

BOOL sp_config_set_ipv6_in_root(NSString *documentsDir, NSString *flavor, BOOL enabled, NSString **problem) {
    return update_in_root(documentsDir, flavor,
                          @{@"useIPv6": enabled ? @"1" : @"0"},
                          @[@"useIPv6"], problem);
}

BOOL sp_config_remove_in_root(NSString *documentsDir, NSString *flavor, BOOL *removedOut, NSString **problem) {
    if (removedOut) *removedOut = NO;
    if (problem) *problem = nil;
    NSLock *lock = config_write_lock();
    [lock lock];
    int wtffd = open_flavor_wtf_dir(documentsDir, flavor, NO, problem);
    if (wtffd == -2) {
        [lock unlock];
        return YES;
    }
    if (wtffd < 0) {
        [lock unlock];
        return NO;
    }
    BOOL ok = YES;
    if (unlinkat(wtffd, "Config.wtf", 0) == 0) {
        if (removedOut) *removedOut = YES;
        (void)fsync(wtffd);
    } else if (errno != ENOENT) {
        int e = errno;
        ok = NO;
        if (problem) *problem = [NSString stringWithFormat:@"couldn't delete Config.wtf (errno %d)", e];
    }
    close(wtffd);
    [lock unlock];
    return ok;
}

BOOL sp_config_seed_default_renderscale_in_root(NSString *documentsDir,
                                                NSString *flavor,
                                                BOOL *seededOut,
                                                NSString **problem) {
    if (seededOut) *seededOut = NO;
    if (problem) *problem = nil;
    __block BOOL didSeed = NO;
    __block NSString *transformProblem = nil;
    BOOL ok = sp_config_transform_in_root(documentsDir, flavor, ^NSString *(NSString *text, BOOL existed, BOOL *writeOut) {
        didSeed = NO;
        NSDictionary<NSString *, NSString *> *managed = existed ? sp_config_parse_managed(text) : @{};
        if (managed[@"RenderScale"] != nil || detect_preset_from_managed(managed, flavor) != SPGraphicsPresetCustom) {
            *writeOut = NO;
            return text;
        }
        *writeOut = YES;
        didSeed = YES;
        NSString *err = nil;
        NSString *res = sp_config_apply_updates(text, @{@"RenderScale": @"0.5"}, @[@"RenderScale"], &err);
        if (!res) transformProblem = err;
        return res;
    }, problem);
    if (!ok && problem && !*problem && transformProblem) *problem = transformProblem;
    if (ok && seededOut) *seededOut = didSeed;
    return ok;
}
