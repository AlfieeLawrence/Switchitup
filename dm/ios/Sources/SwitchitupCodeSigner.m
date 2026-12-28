// SwitchitupCodeSigner.m: Native Apple Security.framework + CommonCrypto Mach-O ARM64 dylib
// CMS/PKCS#7 signer. Zero third-party crypto dependencies; stores secrets only in iOS Keychain.
#import <Foundation/Foundation.h>
#import <Security/Security.h>
#import <CommonCrypto/CommonDigest.h>
#include <mach-o/loader.h>
#include <sys/stat.h>
#include <fcntl.h>
#include <stdio.h>
#include <unistd.h>
#include <string.h>
#include <stdlib.h>

#include "SwitchitupCodeSigner.h"

__asm__(".linker_option \"-framework\", \"Security\"");

static NSString *const kKeychainService = @"com.switchitup.codesigner";
static NSString *const kAcctP12Bundle   = @"p12_bundle";
static NSString *const kAcctP12Data     = @"p12_data";
static NSString *const kAcctP12Pass     = @"p12_pass";
static NSString *const kAcctProvision   = @"mobileprovision";

static NSString *const kPrefSummary     = @"sw.signer.summary";
static NSString *const kPrefTeamID      = @"sw.signer.team_id";
static NSString *const kPrefThumbprint  = @"sw.signer.thumbprint";
static NSString *const kPrefProvName    = @"sw.signer.prov_name";

static void set_str(char *buf, size_t cap, NSString *s) {
    if (buf && cap > 0) strlcpy(buf, s.UTF8String ?: "", cap);
}

// MARK: - iOS Keychain Helpers

static BOOL kc_set(NSString *account, NSData *data) {
    NSDictionary *query = @{
        (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
        (__bridge id)kSecAttrService: kKeychainService,
        (__bridge id)kSecAttrAccount: account,
    };
    OSStatus status = SecItemUpdate((__bridge CFDictionaryRef)query,
                                    (__bridge CFDictionaryRef)@{(__bridge id)kSecValueData: data});
    if (status != errSecItemNotFound) return status == errSecSuccess;
    NSMutableDictionary *attrs = [query mutableCopy];
    attrs[(__bridge id)kSecValueData] = data;
    attrs[(__bridge id)kSecAttrAccessible] = (__bridge id)kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly;
    return SecItemAdd((__bridge CFDictionaryRef)attrs, NULL) == errSecSuccess;
}

static NSData *kc_get_status(NSString *account, OSStatus *statusOut) {
    NSDictionary *query = @{
        (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
        (__bridge id)kSecAttrService: kKeychainService,
        (__bridge id)kSecAttrAccount: account,
        (__bridge id)kSecReturnData: @YES,
        (__bridge id)kSecMatchLimit: (__bridge id)kSecMatchLimitOne,
    };
    CFTypeRef out = NULL;
    OSStatus st = SecItemCopyMatching((__bridge CFDictionaryRef)query, &out);
    if (statusOut) *statusOut = st;
    if (st != errSecSuccess || !out) return nil;
    return (__bridge_transfer NSData *)out;
}

static NSData *kc_get(NSString *account) { return kc_get_status(account, NULL); }

static void kc_delete(NSString *account) {
    NSDictionary *query = @{
        (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
        (__bridge id)kSecAttrService: kKeychainService,
        (__bridge id)kSecAttrAccount: account,
    };
    OSStatus status = SecItemDelete((__bridge CFDictionaryRef)query);
    if (status != errSecSuccess && status != errSecItemNotFound)
        fprintf(stderr, "[RED] signer: Keychain removal failed (OSStatus %d)\n", (int)status);
}

static BOOL stored_p12(NSData **dataOut, NSData **passwordOut) {
    OSStatus status = errSecSuccess;
    NSData *bundle = kc_get_status(kAcctP12Bundle, &status);
    if (bundle) {
        id value = [NSPropertyListSerialization propertyListWithData:bundle options:NSPropertyListImmutable format:nil error:nil];
        if (![value isKindOfClass:NSDictionary.class]) return NO;
        NSData *data = value[@"data"], *password = value[@"password"];
        if (![data isKindOfClass:NSData.class] || ![password isKindOfClass:NSData.class]) return NO;
        if (dataOut) *dataOut = data;
        if (passwordOut) *passwordOut = password;
        return data.length > 0;
    }
    if (status != errSecItemNotFound) return NO;
    NSData *data = kc_get(kAcctP12Data);
    NSData *password = kc_get(kAcctP12Pass);
    if (dataOut) *dataOut = data;
    if (passwordOut) *passwordOut = password;
    return data.length > 0 && password != nil;
}

// MARK: - Minimal ASN.1 DER Builder & X.509 Parser

static NSData *der_len(NSUInteger len) {
    NSMutableData *d = [NSMutableData data];
    if (len < 0x80) {
        uint8_t b = (uint8_t)len;
        [d appendBytes:&b length:1];
    } else {
        uint8_t buf[8]; int n = 0;
        NSUInteger v = len;
        while (v > 0) { buf[n++] = (uint8_t)(v & 0xff); v >>= 8; }
        uint8_t hdr = (uint8_t)(0x80 | n);
        [d appendBytes:&hdr length:1];
        for (int i = n - 1; i >= 0; i--) [d appendBytes:&buf[i] length:1];
    }
    return d;
}

static NSData *der_tlv(uint8_t tag, NSData *body) {
    NSMutableData *out = [NSMutableData dataWithCapacity:body.length + 8];
    [out appendBytes:&tag length:1];
    [out appendData:der_len(body.length)];
    [out appendData:body];
    return out;
}

static NSData *der_concat(NSArray<NSData *> *parts) {
    NSMutableData *out = [NSMutableData data];
    for (NSData *p in parts) [out appendData:p];
    return out;
}

static NSData *der_seq(NSArray<NSData *> *items) { return der_tlv(0x30, der_concat(items)); }

static NSData *der_set_sorted(NSArray<NSData *> *items) {
    NSArray<NSData *> *sorted = [items sortedArrayUsingComparator:^NSComparisonResult(NSData *a, NSData *b) {
        NSUInteger minLen = MIN(a.length, b.length);
        int cmp = memcmp(a.bytes, b.bytes, minLen);
        if (cmp != 0) return cmp < 0 ? NSOrderedAscending : NSOrderedDescending;
        if (a.length == b.length) return NSOrderedSame;
        return a.length < b.length ? NSOrderedAscending : NSOrderedDescending;
    }];
    return der_tlv(0x31, der_concat(sorted));
}

static NSData *der_int_u8(uint8_t v) { return der_tlv(0x02, [NSData dataWithBytes:&v length:1]); }
static NSData *der_null(void) { static const uint8_t z[2] = {0x05, 0x00}; return [NSData dataWithBytes:z length:2]; }
static NSData *der_oid(const uint8_t *bytes, size_t len) { return der_tlv(0x06, [NSData dataWithBytes:bytes length:len]); }
static NSData *der_octet(NSData *d) { return der_tlv(0x04, d); }

static BOOL der_read_tlv(const uint8_t *buf, size_t len, size_t *off, uint8_t *tag_out, size_t *val_off, size_t *val_len) {
    if (*off >= len) return NO;
    uint8_t tag = buf[(*off)++];
    if (*off >= len) return NO;
    uint8_t l0 = buf[(*off)++];
    size_t vlen = 0;
    if (l0 < 0x80) {
        vlen = l0;
    } else {
        int n = l0 & 0x7f;
        if (n == 0 || n > 4 || *off + (size_t)n > len) return NO;
        for (int i = 0; i < n; i++) vlen = (vlen << 8) | buf[(*off)++];
    }
    if (*off + vlen > len) return NO;
    if (tag_out) *tag_out = tag;
    if (val_off) *val_off = *off;
    if (val_len) *val_len = vlen;
    *off += vlen;
    return YES;
}

// Extracts raw DER serialNumber TLV, raw DER issuer TLV, and optional OU (10-char Team ID) from an X.509 cert DER.
static NSString *x509_format_time(uint8_t tag, const uint8_t *bytes, size_t len) {
    NSString *raw = [[NSString alloc] initWithBytes:bytes length:len encoding:NSASCIIStringEncoding];
    if (!raw) return nil;
    if (tag == 0x17 && raw.length >= 6) {
        NSInteger yy = [raw substringWithRange:NSMakeRange(0, 2)].integerValue;
        NSInteger yyyy = (yy >= 50) ? (1900 + yy) : (2000 + yy);
        return [NSString stringWithFormat:@"%04ld-%@-%@", (long)yyyy, [raw substringWithRange:NSMakeRange(2, 2)], [raw substringWithRange:NSMakeRange(4, 2)]];
    }
    if (tag == 0x18 && raw.length >= 8) {
        return [NSString stringWithFormat:@"%@-%@-%@", [raw substringWithRange:NSMakeRange(0, 4)], [raw substringWithRange:NSMakeRange(4, 2)], [raw substringWithRange:NSMakeRange(6, 2)]];
    }
    return nil;
}

static BOOL x509_extract_fields(NSData *certDER, NSData **serialTLV, NSData **issuerTLV, NSString **teamOU, NSString **expiryOut) {
    const uint8_t *b = certDER.bytes; size_t n = certDER.length, off = 0;
    uint8_t tag = 0; size_t vo = 0, vl = 0;
    // Certificate SEQUENCE
    if (!der_read_tlv(b, n, &off, &tag, &vo, &vl) || tag != 0x30) return NO;
    size_t c_off = vo, c_end = vo + vl;
    // TBSCertificate SEQUENCE
    if (!der_read_tlv(b, c_end, &c_off, &tag, &vo, &vl) || tag != 0x30) return NO;
    size_t t_off = vo, t_end = vo + vl;

    // Optional [0] EXPLICIT version
    size_t peek = t_off;
    if (!der_read_tlv(b, t_end, &peek, &tag, &vo, &vl)) return NO;
    if (tag == 0xA0) t_off = peek;

    // serialNumber INTEGER (keep full TLV)
    size_t ser_start = t_off;
    if (!der_read_tlv(b, t_end, &t_off, &tag, &vo, &vl) || tag != 0x02) return NO;
    if (serialTLV) *serialTLV = [NSData dataWithBytes:b + ser_start length:t_off - ser_start];

    // signature AlgorithmIdentifier
    if (!der_read_tlv(b, t_end, &t_off, &tag, &vo, &vl) || tag != 0x30) return NO;

    // issuer Name SEQUENCE (keep full TLV)
    size_t iss_start = t_off;
    if (!der_read_tlv(b, t_end, &t_off, &tag, &vo, &vl) || tag != 0x30) return NO;
    if (issuerTLV) *issuerTLV = [NSData dataWithBytes:b + iss_start length:t_off - iss_start];

    // validity SEQUENCE { notBefore, notAfter }
    if (!der_read_tlv(b, t_end, &t_off, &tag, &vo, &vl) || tag != 0x30) return NO;
    if (expiryOut) {
        size_t v_off = vo, v_end = vo + vl;
        uint8_t t1 = 0, t2 = 0; size_t o1 = 0, l1 = 0, o2 = 0, l2 = 0;
        if (der_read_tlv(b, v_end, &v_off, &t1, &o1, &l1) && der_read_tlv(b, v_end, &v_off, &t2, &o2, &l2)) {
            NSString *exp = x509_format_time(t2, b + o2, l2);
            if (exp.length) *expiryOut = exp;
        }
    }

    // subject Name SEQUENCE -> look for OID 2.5.4.11 (OU = 55 04 0B)
    if (teamOU && der_read_tlv(b, t_end, &t_off, &tag, &vo, &vl) && tag == 0x30) {
        static const uint8_t oidOU[3] = {0x55, 0x04, 0x0B};
        size_t s_off = vo, s_end = vo + vl;
        while (s_off < s_end) {
            uint8_t rtag = 0; size_t rvo = 0, rvl = 0;
            if (!der_read_tlv(b, s_end, &s_off, &rtag, &rvo, &rvl) || rtag != 0x31) break;
            size_t a_off = rvo, a_end = rvo + rvl;
            while (a_off < a_end) {
                uint8_t atag = 0; size_t avo = 0, avl = 0;
                if (!der_read_tlv(b, a_end, &a_off, &atag, &avo, &avl) || atag != 0x30) break;
                size_t p_off = avo, p_end = avo + avl;
                uint8_t otag = 0, vtag = 0; size_t ovo = 0, ovl = 0, vvo = 0, vvl = 0;
                if (der_read_tlv(b, p_end, &p_off, &otag, &ovo, &ovl)
                    && der_read_tlv(b, p_end, &p_off, &vtag, &vvo, &vvl)
                    && otag == 0x06 && ovl == 3 && memcmp(b + ovo, oidOU, 3) == 0 && vvl > 0) {
                    NSString *val = [[NSString alloc] initWithBytes:b + vvo length:vvl encoding:NSUTF8StringEncoding];
                    if (val.length) *teamOU = val;
                }
            }
        }
    }
    return YES;
}

static NSString *sha1_hex(NSData *d) {
    uint8_t h[CC_SHA1_DIGEST_LENGTH];
    CC_SHA1(d.bytes, (CC_LONG)d.length, h);
    char hex[41];
    for (int i = 0; i < CC_SHA1_DIGEST_LENGTH; i++) snprintf(hex + i * 2, 3, "%02x", h[i]);
    return @(hex);
}

static NSData *sha1_data(NSData *d) {
    uint8_t h[CC_SHA1_DIGEST_LENGTH];
    CC_SHA1(d.bytes, (CC_LONG)d.length, h);
    return [NSData dataWithBytes:h length:sizeof h];
}

static NSData *sha256_data(NSData *d) {
    uint8_t h[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(d.bytes, (CC_LONG)d.length, h);
    return [NSData dataWithBytes:h length:sizeof h];
}

// MARK: - Certificate & Provisioning Profile Import / Removal

static BOOL parse_p12(NSData *p12Data, NSString *password,
                      SecIdentityRef *identityOut,
                      NSArray<NSData *> **certChainDEROut,
                      NSString **cnOut,
                      NSString **teamOut,
                      NSString **expiryOut,
                      NSString **thumbOut,
                      NSString **errOut) {
    NSDictionary *opts = @{ (__bridge id)kSecImportExportPassphrase: password ?: @"" };
    CFArrayRef items = NULL;
    OSStatus st = SecPKCS12Import((__bridge CFDataRef)p12Data, (__bridge CFDictionaryRef)opts, &items);
    if (st != errSecSuccess || !items || CFArrayGetCount(items) == 0) {
        if (items) CFRelease(items);
        if (errOut) {
            *errOut = (st == errSecAuthFailed)
                ? @"Incorrect certificate password."
                : [NSString stringWithFormat:@"Could not read .p12 certificate (OSStatus %d).", (int)st];
        }
        return NO;
    }
    NSDictionary *first = (__bridge NSDictionary *)CFArrayGetValueAtIndex(items, 0);
    SecIdentityRef ident = (__bridge SecIdentityRef)first[(__bridge id)kSecImportItemIdentity];
    if (!ident) {
        CFRelease(items);
        if (errOut) *errOut = @"The .p12 file does not contain a signing identity (certificate + private key).";
        return NO;
    }
    SecCertificateRef leaf = NULL;
    if (SecIdentityCopyCertificate(ident, &leaf) != errSecSuccess || !leaf) {
        CFRelease(items);
        if (errOut) *errOut = @"Could not extract signing certificate from .p12.";
        return NO;
    }
    NSData *leafDER = (__bridge_transfer NSData *)SecCertificateCopyData(leaf);
    NSString *cn = (__bridge_transfer NSString *)SecCertificateCopySubjectSummary(leaf);
    NSString *ou = nil, *exp = nil;
    x509_extract_fields(leafDER, NULL, NULL, &ou, &exp);
    if (expiryOut) *expiryOut = exp ?: @"";

    NSMutableArray<NSData *> *chain = [NSMutableArray array];
    if (leafDER) [chain addObject:leafDER];
    NSArray *rawChain = first[(__bridge id)kSecImportItemCertChain];
    for (id obj in rawChain) {
        SecCertificateRef c = (__bridge SecCertificateRef)obj;
        NSData *der = (__bridge_transfer NSData *)SecCertificateCopyData(c);
        if (der && ![chain containsObject:der]) [chain addObject:der];
    }

    if (identityOut) { CFRetain(ident); *identityOut = ident; }
    if (certChainDEROut) *certChainDEROut = chain;
    if (cnOut) *cnOut = cn ?: @"Signing Certificate";
    if (teamOut) *teamOut = ou ?: @"";
    if (thumbOut) *thumbOut = leafDER ? sha1_hex(leafDER) : @"";
    CFRelease(leaf);
    CFRelease(items);
    return YES;
}

int sw_signer_import_p12(const char *p12_path, const char *password,
                         char *summary_out, size_t summary_cap,
                         char *err_out, size_t err_cap) {
    if (!p12_path || !*p12_path) { set_str(err_out, err_cap, @"Invalid .p12 path."); return 0; }
    NSData *data = [NSData dataWithContentsOfFile:@(p12_path)];
    if (!data.length) { set_str(err_out, err_cap, @"Could not read the selected .p12 file."); return 0; }
    NSString *pwd = password ? @(password) : @"";
    NSString *cn = nil, *team = nil, *thumb = nil, *err = nil;
    SecIdentityRef ident = NULL;
    NSString *expiry = nil;
    if (!parse_p12(data, pwd, &ident, NULL, &cn, &team, &expiry, &thumb, &err)) {
        set_str(err_out, err_cap, err ?: @"Invalid .p12 certificate.");
        return 0;
    }
    if (ident) CFRelease(ident);
    NSData *bundle = [NSPropertyListSerialization dataWithPropertyList:@{@"data": data, @"password": [pwd dataUsingEncoding:NSUTF8StringEncoding]}
                                                                 format:NSPropertyListBinaryFormat_v1_0 options:0 error:nil];
    if (!bundle || !kc_set(kAcctP12Bundle, bundle)) {
        set_str(err_out, err_cap, @"Could not save certificate to iOS Keychain.");
        return 0;
    }
    kc_delete(kAcctP12Data);
    kc_delete(kAcctP12Pass);
    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    NSMutableString *summaryM = [NSMutableString stringWithString:(cn ?: @"Certificate")];
    if (team.length) [summaryM appendFormat:@" (Team %@)", team];
    if (expiry.length) [summaryM appendFormat:@" • Expires %@", expiry];
    NSString *summary = [summaryM copy];
    [ud setObject:summary forKey:kPrefSummary];
    if (team.length) [ud setObject:team forKey:kPrefTeamID];
    else [ud removeObjectForKey:kPrefTeamID];
    [ud setObject:thumb forKey:kPrefThumbprint];
    set_str(summary_out, summary_cap, summary);
    return 1;
}

int sw_signer_import_provision(const char *prov_path,
                               char *summary_out, size_t summary_cap,
                               char *err_out, size_t err_cap) {
    if (!prov_path || !*prov_path) { set_str(err_out, err_cap, @"Invalid provisioning profile path."); return 0; }
    NSData *data = [NSData dataWithContentsOfFile:@(prov_path)];
    if (!data.length) { set_str(err_out, err_cap, @"Could not read the selected .mobileprovision file."); return 0; }
    NSString *raw = [[NSString alloc] initWithData:data encoding:NSISOLatin1StringEncoding];
    NSRange r1 = [raw rangeOfString:@"<plist"];
    NSRange r2 = [raw rangeOfString:@"</plist>"];
    if (r1.location == NSNotFound || r2.location == NSNotFound || r2.location <= r1.location) {
        set_str(err_out, err_cap, @"Selected file is not a valid Apple .mobileprovision profile.");
        return 0;
    }
    NSString *xml = [raw substringWithRange:NSMakeRange(r1.location, NSMaxRange(r2) - r1.location)];
    NSDictionary *plist = [NSPropertyListSerialization propertyListWithData:[xml dataUsingEncoding:NSUTF8StringEncoding]
                                                                    options:NSPropertyListImmutable format:nil error:nil];
    if (![plist isKindOfClass:NSDictionary.class]) {
        set_str(err_out, err_cap, @"Could not parse provisioning profile plist.");
        return 0;
    }
    if (!kc_set(kAcctProvision, data)) {
        set_str(err_out, err_cap, @"Could not save provisioning profile to Keychain.");
        return 0;
    }
    NSArray *teams = plist[@"TeamIdentifier"];
    NSString *team = ([teams isKindOfClass:NSArray.class] && teams.count) ? [teams.firstObject description] : @"";
    NSString *name = [plist[@"Name"] description] ?: @"Provisioning Profile";
    NSDate *expDate = [plist[@"ExpirationDate"] isKindOfClass:NSDate.class] ? plist[@"ExpirationDate"] : nil;
    if (expDate) {
        NSDateFormatter *df = [NSDateFormatter new];
        df.dateFormat = @"yyyy-MM-dd";
        name = [NSString stringWithFormat:@"%@ (Expires %@)", name, [df stringFromDate:expDate]];
    }
    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    if (team.length && ![ud stringForKey:kPrefTeamID].length) [ud setObject:team forKey:kPrefTeamID];
    [ud setObject:name forKey:kPrefProvName];
    NSString *summary = team.length ? [NSString stringWithFormat:@"%@ (Team %@)", name, team] : name;
    set_str(summary_out, summary_cap, summary);
    return 1;
}

void sw_signer_clear_credentials(void) {
    kc_delete(kAcctP12Data);
    kc_delete(kAcctP12Pass);
    kc_delete(kAcctP12Bundle);
    kc_delete(kAcctProvision);
    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    [ud removeObjectForKey:kPrefSummary];
    [ud removeObjectForKey:kPrefTeamID];
    [ud removeObjectForKey:kPrefThumbprint];
    [ud removeObjectForKey:kPrefProvName];
}

bool sw_signer_has_certificate(void) {
    return stored_p12(NULL, NULL);
}

static NSString *read_app_signing_team_id(void) {
    NSString *mp = [NSBundle.mainBundle pathForResource:@"embedded" ofType:@"mobileprovision"];
    if (mp.length) {
        NSData *d = [NSData dataWithContentsOfFile:mp];
        if (d.length > 0) {
            NSString *s = [[NSString alloc] initWithData:d encoding:NSISOLatin1StringEncoding];
            NSRange a = [s rangeOfString:@"<plist"];
            NSRange b = [s rangeOfString:@"</plist>"];
            if (a.location != NSNotFound && b.location != NSNotFound && b.location > a.location) {
                NSData *xml = [[s substringWithRange:NSMakeRange(a.location, NSMaxRange(b) - a.location)] dataUsingEncoding:NSUTF8StringEncoding];
                NSDictionary *plist = [NSPropertyListSerialization propertyListWithData:xml options:0 format:NULL error:NULL];
                NSArray *teams = [plist isKindOfClass:NSDictionary.class] ? plist[@"TeamIdentifier"] : nil;
                if ([teams isKindOfClass:NSArray.class] && teams.count > 0 && [teams.firstObject isKindOfClass:NSString.class]) {
                    return teams.firstObject;
                }
            }
        }
    }
    NSString *exe = NSBundle.mainBundle.executablePath;
    if (exe.length) {
        NSData *ed = [NSData dataWithContentsOfFile:exe options:NSDataReadingMappedIfSafe error:NULL];
        if (ed.length > sizeof(struct mach_header_64)) {
            const uint8_t *b = ed.bytes;
            const struct mach_header_64 *mh = (const struct mach_header_64 *)b;
            if (mh->magic == MH_MAGIC_64) {
                size_t off = sizeof(struct mach_header_64);
                for (uint32_t i = 0; i < mh->ncmds && off + sizeof(struct load_command) <= ed.length; i++) {
                    const struct load_command *lc = (const struct load_command *)(b + off);
                    if (lc->cmd == LC_CODE_SIGNATURE && off + sizeof(struct linkedit_data_command) <= ed.length) {
                        const struct linkedit_data_command *ld = (const struct linkedit_data_command *)(b + off);
                        if ((size_t)ld->dataoff + ld->datasize <= ed.length && ld->datasize >= 12) {
                            const uint8_t *sb = b + ld->dataoff;
                            uint32_t magic = OSSwapBigToHostInt32(*(const uint32_t *)(sb));
                            uint32_t count = OSSwapBigToHostInt32(*(const uint32_t *)(sb + 8));
                            if (magic == 0xFADE0CC0 && count < 16) {
                                for (uint32_t j = 0; j < count; j++) {
                                    uint32_t type = OSSwapBigToHostInt32(*(const uint32_t *)(sb + 12 + j * 8));
                                    uint32_t boff = OSSwapBigToHostInt32(*(const uint32_t *)(sb + 16 + j * 8));
                                    if (type == 0 && boff + 52 <= ld->datasize) {
                                        const uint8_t *cd = sb + boff;
                                        uint32_t ver = OSSwapBigToHostInt32(*(const uint32_t *)(cd + 8));
                                        if (ver >= 0x20200) {
                                            uint32_t teamOff = OSSwapBigToHostInt32(*(const uint32_t *)(cd + 48));
                                            if (teamOff > 0 && boff + teamOff < ld->datasize) {
                                                NSString *tid = [NSString stringWithUTF8String:(const char *)(cd + teamOff)];
                                                if (tid.length > 0) return tid;
                                            }
                                        }
                                    }
                                }
                            }
                        }
                        break;
                    }
                    if (lc->cmdsize < 8) break;
                    off += lc->cmdsize;
                }
            }
        }
    }
    return nil;
}

void sw_signer_cert_summary(char *out, size_t cap) {
    if (!out || cap == 0) return;
    if (!sw_signer_has_certificate()) { out[0] = 0; return; }
    NSString *s = [NSUserDefaults.standardUserDefaults stringForKey:kPrefSummary] ?: @"Certificate Installed";
    NSString *prov = [NSUserDefaults.standardUserDefaults stringForKey:kPrefProvName];
    if (prov.length) s = [NSString stringWithFormat:@"%@ • Profile: %@", s, prov];
    set_str(out, cap, s);
}

bool sw_signer_team_mismatch_warning(char *out, size_t cap) {
    if (!out || cap == 0) return false;
    out[0] = 0;
    if (!sw_signer_has_certificate()) return false;
    NSString *certTeam = [NSUserDefaults.standardUserDefaults stringForKey:kPrefTeamID] ?: @"";
    NSString *appTeam = read_app_signing_team_id() ?: @"";
    if (certTeam.length > 0 && appTeam.length > 0 && ![certTeam isEqualToString:appTeam]) {
        set_str(out, cap, [NSString stringWithFormat:@"Team mismatch: your .p12 is Team %@, but Switchitup is signed by Team %@. Separately signed game code normally needs to match Switchitup's signing team.", certTeam, appTeam]);
        return true;
    }
    return false;
}

static NSString *dylib_state_key(const char *title_id) {
    return [NSString stringWithFormat:@"sw.signer.signed.%s", (title_id && *title_id) ? title_id : "unknown"];
}

static NSString *dylib_fingerprint(const char *dylib_path, NSString *thumb) {
    struct stat st;
    if (!dylib_path || stat(dylib_path, &st) != 0) return nil;
    return [NSString stringWithFormat:@"%lld|%ld|%@", (long long)st.st_size, (long)st.st_mtime, thumb ?: @""];
}

bool sw_signer_is_signed_for_current_cert(const char *dylib_path, const char *title_id) {
    if (!sw_signer_has_certificate()) return false;
    NSString *thumb = [NSUserDefaults.standardUserDefaults stringForKey:kPrefThumbprint];
    if (!thumb.length) return false;
    NSString *cur = dylib_fingerprint(dylib_path, thumb);
    if (!cur.length) return false;
    NSString *saved = [NSUserDefaults.standardUserDefaults stringForKey:dylib_state_key(title_id)];
    return saved && [saved isEqualToString:cur];
}

// MARK: - Mach-O CodeDirectory & CMS/PKCS#7 Builder

static void append_be32(NSMutableData *d, uint32_t v) { uint32_t be = OSSwapHostToBigInt32(v); [d appendBytes:&be length:4]; }
static void append_be64(NSMutableData *d, uint64_t v) { uint64_t be = OSSwapHostToBigInt64(v); [d appendBytes:&be length:8]; }

static NSData *build_code_directory(const uint8_t *macho, uint32_t codeLimit,
                                    NSString *ident, NSString *teamID,
                                    NSData *reqBlob, BOOL isSHA256) {
    const uint8_t hashType = isSHA256 ? 2 : 1;
    const uint8_t hashSize = isSHA256 ? 32 : 20;
    const uint32_t pageSize = 4096;
    const uint32_t nCodeSlots = (codeLimit + pageSize - 1) / pageSize;
    const uint32_t nSpecialSlots = 2;   // -2 = Requirements, -1 = Info.plist (zeroed for dylib)

    NSData *identData = [ident dataUsingEncoding:NSUTF8StringEncoding];
    NSData *teamData = teamID.length ? [teamID dataUsingEncoding:NSUTF8StringEncoding] : nil;

    // CodeDirectory v0x20400 header = 88 bytes
    const uint32_t hdrLen = 88;
    const uint32_t identOff = hdrLen;
    const uint32_t teamOff = teamData ? (identOff + (uint32_t)identData.length + 1) : 0;
    const uint32_t hashesStart = (teamData ? (teamOff + (uint32_t)teamData.length + 1) : (identOff + (uint32_t)identData.length + 1));
    const uint32_t hashOff = hashesStart + nSpecialSlots * hashSize;
    const uint32_t totalLen = hashOff + nCodeSlots * hashSize;

    NSMutableData *cd = [NSMutableData dataWithCapacity:totalLen];
    append_be32(cd, 0xfade0c02);    // CSMAGIC_CODEDIRECTORY
    append_be32(cd, totalLen);      // length
    append_be32(cd, 0x00020400);    // version 2.4.0 (supports teamID + execSeg)
    append_be32(cd, 0);             // flags = 0 (real certificate signature, NOT ad-hoc)
    append_be32(cd, hashOff);       // hashOffset
    append_be32(cd, identOff);      // identOffset
    append_be32(cd, nSpecialSlots); // nSpecialSlots
    append_be32(cd, nCodeSlots);    // nCodeSlots
    append_be32(cd, codeLimit);     // codeLimit
    uint8_t hmeta[4] = { hashSize, hashType, 0, 12 }; // pageSize = 2^12 = 4096
    [cd appendBytes:hmeta length:4];
    append_be32(cd, 0);             // spare2
    append_be32(cd, 0);             // scatterOffset
    append_be32(cd, teamOff);       // teamOffset
    append_be32(cd, 0);             // spare3
    append_be64(cd, 0);             // codeLimit64
    append_be64(cd, 0);             // execSegBase
    append_be64(cd, 0);             // execSegLimit
    append_be64(cd, 0);             // execSegFlags

    // Strings
    [cd appendData:identData];
    uint8_t nul = 0; [cd appendBytes:&nul length:1];
    if (teamData) {
        [cd appendData:teamData];
        [cd appendBytes:&nul length:1];
    }

    // Special slot -2 (Requirements hash) & -1 (Info.plist = zeros for standalone dylib)
    NSData *reqHash = isSHA256 ? sha256_data(reqBlob) : sha1_data(reqBlob);
    [cd appendData:reqHash];
    uint8_t zeros[32] = {0};
    [cd appendBytes:zeros length:hashSize];

    // Code page hashes
    for (uint32_t i = 0; i < nCodeSlots; i++) {
        uint32_t off = i * pageSize;
        uint32_t sz = (off + pageSize <= codeLimit) ? pageSize : (codeLimit - off);
        uint8_t digest[32];
        if (isSHA256) CC_SHA256(macho + off, sz, digest);
        else CC_SHA1(macho + off, sz, digest);
        [cd appendBytes:digest length:hashSize];
    }
    return cd;
}

static NSData *build_cms_signature(SecIdentityRef identity,
                                   NSArray<NSData *> *certChainDER,
                                   NSData *cdSha1,
                                   NSData *cdSha256,
                                   NSString **errOut) {
    SecKeyRef privKey = NULL;
    if (SecIdentityCopyPrivateKey(identity, &privKey) != errSecSuccess || !privKey) {
        if (errOut) *errOut = @"Could not access private key from .p12 certificate.";
        return nil;
    }
    NSData *leafDER = certChainDER.firstObject;
    NSData *serialTLV = nil, *issuerTLV = nil;
    if (!leafDER || !x509_extract_fields(leafDER, &serialTLV, &issuerTLV, NULL, NULL)) {
        CFRelease(privKey);
        if (errOut) *errOut = @"Could not parse leaf certificate issuer/serial.";
        return nil;
    }

    // OIDs
    static const uint8_t oidSignedData[]     = {0x2A,0x86,0x48,0x86,0xF7,0x0D,0x01,0x07,0x02};
    static const uint8_t oidData[]           = {0x2A,0x86,0x48,0x86,0xF7,0x0D,0x01,0x07,0x01};
    static const uint8_t oidSha256[]         = {0x60,0x86,0x48,0x01,0x65,0x03,0x04,0x02,0x01};
    static const uint8_t oidContentType[]    = {0x2A,0x86,0x48,0x86,0xF7,0x0D,0x01,0x09,0x03};
    static const uint8_t oidMessageDigest[]  = {0x2A,0x86,0x48,0x86,0xF7,0x0D,0x01,0x09,0x04};
    static const uint8_t oidAppleCDHashes[]  = {0x2A,0x86,0x48,0x86,0xF7,0x63,0x64,0x09,0x01};
    static const uint8_t oidAppleCDHashes2[] = {0x2A,0x86,0x48,0x86,0xF7,0x63,0x64,0x09,0x02};
    static const uint8_t oidRsaSha256[]      = {0x2A,0x86,0x48,0x86,0xF7,0x0D,0x01,0x01,0x0B};
    static const uint8_t oidEcdsaSha256[]    = {0x2A,0x86,0x48,0xCE,0x3D,0x04,0x03,0x02};

    NSData *algSha256 = der_seq(@[der_oid(oidSha256, sizeof oidSha256), der_null()]);
    NSData *h1 = sha1_data(cdSha1);
    NSData *h256 = sha256_data(cdSha256);
    NSData *h256_20 = [h256 subdataWithRange:NSMakeRange(0, 20)];
    NSData *msgDigest = sha256_data(cdSha1);

    // Apple CDHashes XML plist (1.2.840.113635.100.9.1)
    NSString *plistStr = [NSString stringWithFormat:
        @"<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"
        @"<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">\n"
        @"<plist version=\"1.0\">\n<dict>\n\t<key>cdhashes</key>\n\t<array>\n\t\t<data>%@</data>\n\t\t<data>%@</data>\n\t</array>\n</dict>\n</plist>\n",
        [h1 base64EncodedStringWithOptions:0],
        [h256_20 base64EncodedStringWithOptions:0]];
    NSData *attrContentType = der_seq(@[der_oid(oidContentType, sizeof oidContentType), der_set_sorted(@[der_oid(oidData, sizeof oidData)])]);
    NSData *attrMsgDigest   = der_seq(@[der_oid(oidMessageDigest, sizeof oidMessageDigest), der_set_sorted(@[der_octet(msgDigest)])]);
    NSData *attrCDHashes    = der_seq(@[der_oid(oidAppleCDHashes, sizeof oidAppleCDHashes), der_set_sorted(@[der_octet([plistStr dataUsingEncoding:NSUTF8StringEncoding])])]);
    NSData *cdHash2Val      = der_seq(@[der_seq(@[der_oid(oidSha256, sizeof oidSha256)]), der_octet(h256)]);
    NSData *attrCDHashes2   = der_seq(@[der_oid(oidAppleCDHashes2, sizeof oidAppleCDHashes2), der_set_sorted(@[cdHash2Val])]);

    NSData *signedAttrsSet = der_set_sorted(@[attrContentType, attrMsgDigest, attrCDHashes, attrCDHashes2]);

    // Determine key algorithm (RSA vs ECDSA)
    BOOL isEC = NO;
    NSDictionary *keyAttrs = (__bridge_transfer NSDictionary *)SecKeyCopyAttributes(privKey);
    if ([keyAttrs[(__bridge id)kSecAttrKeyType] isEqual:(__bridge id)kSecAttrKeyTypeECSECPrimeRandom]) isEC = YES;
    SecKeyAlgorithm secAlg = isEC ? kSecKeyAlgorithmECDSASignatureMessageX962SHA256 : kSecKeyAlgorithmRSASignatureMessagePKCS1v15SHA256;

    CFErrorRef cfErr = NULL;
    NSData *sig = (__bridge_transfer NSData *)SecKeyCreateSignature(privKey, secAlg, (__bridge CFDataRef)signedAttrsSet, &cfErr);
    CFRelease(privKey);
    if (!sig) {
        NSError *e = (__bridge_transfer NSError *)cfErr;
        if (errOut) *errOut = [NSString stringWithFormat:@"SecKeyCreateSignature failed: %@", e.localizedDescription ?: @"unknown error"];
        return nil;
    }

    // Re-tag signedAttrs SET (0x31) -> [0] IMPLICIT (0xA0) for SignerInfo
    NSMutableData *signedAttrsImplicit = [signedAttrsSet mutableCopy];
    uint8_t a0 = 0xA0;
    [signedAttrsImplicit replaceBytesInRange:NSMakeRange(0, 1) withBytes:&a0];

    NSData *sigAlg = isEC
        ? der_seq(@[der_oid(oidEcdsaSha256, sizeof oidEcdsaSha256)])
        : der_seq(@[der_oid(oidRsaSha256, sizeof oidRsaSha256), der_null()]);

    NSData *signerInfo = der_seq(@[
        der_int_u8(1),
        der_seq(@[issuerTLV, serialTLV]),
        algSha256,
        signedAttrsImplicit,
        sigAlg,
        der_octet(sig),
    ]);

    NSData *certsImplicit = der_tlv(0xA0, der_concat(certChainDER));
    NSData *signedData = der_seq(@[
        der_int_u8(1),
        der_set_sorted(@[algSha256]),
        der_seq(@[der_oid(oidData, sizeof oidData)]),
        certsImplicit,
        der_set_sorted(@[signerInfo]),
    ]);

    NSData *cmsDER = der_seq(@[
        der_oid(oidSignedData, sizeof oidSignedData),
        der_tlv(0xA0, signedData),
    ]);

    // Wrap in CSMAGIC_BLOBWRAPPER (0xfade0b01)
    NSMutableData *wrapper = [NSMutableData dataWithCapacity:8 + cmsDER.length];
    append_be32(wrapper, 0xfade0b01);
    append_be32(wrapper, (uint32_t)(8 + cmsDER.length));
    [wrapper appendData:cmsDER];
    return wrapper;
}

int sw_signer_sign_dylib(const char *dylib_path, const char *title_id, char *err_out, size_t err_cap) {
    if (!dylib_path || !*dylib_path) { set_str(err_out, err_cap, @"Invalid dylib path."); return 0; }
    NSData *p12Data = nil, *pwdData = nil;
    if (!stored_p12(&p12Data, &pwdData)) {
        set_str(err_out, err_cap, @"No usable signing certificate was found, or the Keychain is unavailable. Unlock the device or import a certificate in Settings.");
        return 0;
    }
    NSString *pwd = pwdData ? [[NSString alloc] initWithData:pwdData encoding:NSUTF8StringEncoding] : @"";
    SecIdentityRef identity = NULL;
    NSArray<NSData *> *chain = nil;
    NSString *cn = nil, *team = nil, *thumb = nil, *err = nil;
    if (!parse_p12(p12Data, pwd, &identity, &chain, &cn, &team, NULL, &thumb, &err)) {
        set_str(err_out, err_cap, err ?: @"Stored signing certificate could not be unlocked.");
        return 0;
    }
    if (!team.length) {
        team = [NSUserDefaults.standardUserDefaults stringForKey:kPrefTeamID] ?: @"";
    }

    NSString *pathStr = @(dylib_path);
    NSMutableData *macho = [NSMutableData dataWithContentsOfFile:pathStr];
    if (macho.length < sizeof(struct mach_header_64)) {
        CFRelease(identity);
        set_str(err_out, err_cap, @"Could not read game.dylib or file is too small.");
        return 0;
    }

    struct mach_header_64 *hdr = (struct mach_header_64 *)macho.mutableBytes;
    if (hdr->magic != MH_MAGIC_64) {
        CFRelease(identity);
        set_str(err_out, err_cap, @"game.dylib is not a thin 64-bit ARM64 Mach-O binary.");
        return 0;
    }

    // Locate __LINKEDIT and LC_CODE_SIGNATURE
    uint8_t *lcPtr = (uint8_t *)(hdr + 1);
    uint8_t *lcEnd = lcPtr + hdr->sizeofcmds;
    if ((size_t)(lcEnd - (uint8_t *)macho.bytes) > macho.length) {
        CFRelease(identity);
        set_str(err_out, err_cap, @"Corrupt Mach-O load commands in game.dylib.");
        return 0;
    }

    struct segment_command_64 *linkedit = NULL;
    struct linkedit_data_command *codesig = NULL;
    uint8_t *p = lcPtr;
    for (uint32_t i = 0; i < hdr->ncmds && p + sizeof(struct load_command) <= lcEnd; i++) {
        struct load_command *lc = (struct load_command *)p;
        if (lc->cmdsize < sizeof(struct load_command) || p + lc->cmdsize > lcEnd) break;
        if (lc->cmd == LC_SEGMENT_64) {
            struct segment_command_64 *seg = (struct segment_command_64 *)p;
            if (!strcmp(seg->segname, "__LINKEDIT")) linkedit = seg;
        } else if (lc->cmd == LC_CODE_SIGNATURE) {
            codesig = (struct linkedit_data_command *)p;
        }
        p += lc->cmdsize;
    }
    if (!linkedit) {
        CFRelease(identity);
        set_str(err_out, err_cap, @"game.dylib is missing __LINKEDIT segment.");
        return 0;
    }

    uint32_t codeLimit = 0;
    if (codesig && codesig->dataoff > 0 && codesig->dataoff <= macho.length) {
        codeLimit = codesig->dataoff;
        macho.length = codeLimit;
    } else {
        // Align to 16 bytes and append LC_CODE_SIGNATURE if room exists before first section
        uint32_t aligned = (uint32_t)((macho.length + 15) & ~15u);
        if (aligned > macho.length) {
            uint8_t pad[16] = {0};
            [macho appendBytes:pad length:aligned - macho.length];
        }
        codeLimit = (uint32_t)macho.length;
        hdr = (struct mach_header_64 *)macho.mutableBytes;
        struct linkedit_data_command *newCS = (struct linkedit_data_command *)((uint8_t *)(hdr + 1) + hdr->sizeofcmds);
        newCS->cmd = LC_CODE_SIGNATURE;
        newCS->cmdsize = sizeof(struct linkedit_data_command);
        newCS->dataoff = codeLimit;
        newCS->datasize = 0;
        hdr->ncmds += 1;
        hdr->sizeofcmds += sizeof(struct linkedit_data_command);
        codesig = newCS;
        // Re-find linkedit pointer after possible realloc
        p = (uint8_t *)(hdr + 1);
        for (uint32_t i = 0; i < hdr->ncmds; i++) {
            struct load_command *lc = (struct load_command *)p;
            if (lc->cmd == LC_SEGMENT_64 && !strcmp(((struct segment_command_64 *)p)->segname, "__LINKEDIT")) {
                linkedit = (struct segment_command_64 *)p;
                break;
            }
            p += lc->cmdsize;
        }
    }

    // Build SuperBlob components (Requirements, SHA-1 CD, SHA-256 CD, CMS SignedData)
    NSMutableData *reqBlob = [NSMutableData dataWithCapacity:12];
    append_be32(reqBlob, 0xfade0c01); append_be32(reqBlob, 12); append_be32(reqBlob, 0);

    NSString *ident = [NSString stringWithFormat:@"com.switchitup.game.%s", (title_id && *title_id) ? title_id : "title"];
    NSData *cdSha1 = build_code_directory(macho.bytes, codeLimit, ident, team, reqBlob, NO);
    NSData *cdSha256 = build_code_directory(macho.bytes, codeLimit, ident, team, reqBlob, YES);
    NSString *cmsErr = nil;
    NSData *cmsBlob = build_cms_signature(identity, chain, cdSha1, cdSha256, &cmsErr);
    CFRelease(identity);
    if (!cmsBlob) {
        set_str(err_out, err_cap, cmsErr ?: @"Failed to create CMS signature.");
        return 0;
    }

    // Assemble CS_SuperBlob (0xfade0cc0) with 4 slots: 0 (CD SHA1), 2 (Req), 0x1000 (CD SHA256), 0x10000 (CMS)
    const uint32_t blobCount = 4;
    const uint32_t superHdrLen = 12 + blobCount * 8;
    uint32_t off0 = superHdrLen;
    uint32_t off1 = off0 + (uint32_t)cdSha1.length;
    uint32_t off2 = off1 + (uint32_t)reqBlob.length;
    uint32_t off3 = off2 + (uint32_t)cdSha256.length;
    uint32_t superLen = off3 + (uint32_t)cmsBlob.length;

    NSMutableData *superBlob = [NSMutableData dataWithCapacity:superLen];
    append_be32(superBlob, 0xfade0cc0);
    append_be32(superBlob, superLen);
    append_be32(superBlob, blobCount);
    append_be32(superBlob, 0x00000000); append_be32(superBlob, off0);
    append_be32(superBlob, 0x00000002); append_be32(superBlob, off1);
    append_be32(superBlob, 0x00001000); append_be32(superBlob, off2);
    append_be32(superBlob, 0x00010000); append_be32(superBlob, off3);
    [superBlob appendData:cdSha1];
    [superBlob appendData:reqBlob];
    [superBlob appendData:cdSha256];
    [superBlob appendData:cmsBlob];

    // Patch LC_CODE_SIGNATURE and __LINKEDIT sizes BEFORE computing final code page hashes!
    // (Mach-O header & load commands are inside page 0, so we must patch them first, then rebuild CDs & CMS!)
    codesig->dataoff = codeLimit;
    codesig->datasize = superLen;
    uint64_t newFileSize = (uint64_t)(codeLimit + superLen) - linkedit->fileoff;
    linkedit->filesize = newFileSize;
    uint64_t alignedVm = (newFileSize + 0x3FFFULL) & ~0x3FFFULL;
    if (alignedVm > linkedit->vmsize) linkedit->vmsize = alignedVm;

    // Recompute CodeDirectories + CMS over the patched Mach-O header (exact final bytes!)
    SecIdentityRef identity2 = NULL;
    NSArray<NSData *> *chain2 = nil;
    if (!parse_p12(p12Data, pwd, &identity2, &chain2, NULL, NULL, NULL, NULL, &err)) {
        set_str(err_out, err_cap, err ?: @"Could not unlock signing certificate for final pass.");
        return 0;
    }
    cdSha1 = build_code_directory(macho.bytes, codeLimit, ident, team, reqBlob, NO);
    cdSha256 = build_code_directory(macho.bytes, codeLimit, ident, team, reqBlob, YES);
    cmsBlob = build_cms_signature(identity2, chain2, cdSha1, cdSha256, &cmsErr);
    CFRelease(identity2);
    if (!cmsBlob) {
        set_str(err_out, err_cap, cmsErr ?: @"Failed to create final CMS signature.");
        return 0;
    }
    // Note: RSA PKCS#1 v1.5 signature length is deterministic; ECDSA DER signature can vary by 1-2 bytes,
    // so pad CMS blob to match reserved superLen if shorter, or re-pad cleanly.
    if (cmsBlob.length < (superLen - off3)) {
        NSMutableData *padded = [cmsBlob mutableCopy];
        uint32_t diff = (superLen - off3) - (uint32_t)cmsBlob.length;
        [padded increaseLengthBy:diff];
        cmsBlob = padded;
    } else if (cmsBlob.length > (superLen - off3)) {
        // Reserve +8 bytes headroom and recompute once (ECDSA max DER growth is 2 bytes)
        uint32_t extra = (uint32_t)cmsBlob.length - (superLen - off3) + 8;
        superLen += extra;
        codesig->datasize = superLen;
        newFileSize = (uint64_t)(codeLimit + superLen) - linkedit->fileoff;
        linkedit->filesize = newFileSize;
        alignedVm = (newFileSize + 0x3FFFULL) & ~0x3FFFULL;
        if (alignedVm > linkedit->vmsize) linkedit->vmsize = alignedVm;
        if (!parse_p12(p12Data, pwd, &identity2, &chain2, NULL, NULL, NULL, NULL, &err)) {
            set_str(err_out, err_cap, err ?: @"Certificate error.");
            return 0;
        }
        cdSha1 = build_code_directory(macho.bytes, codeLimit, ident, team, reqBlob, NO);
        cdSha256 = build_code_directory(macho.bytes, codeLimit, ident, team, reqBlob, YES);
        cmsBlob = build_cms_signature(identity2, chain2, cdSha1, cdSha256, &cmsErr);
        CFRelease(identity2);
        if (!cmsBlob || cmsBlob.length > (superLen - off3)) {
            set_str(err_out, err_cap, cmsErr ?: @"CMS signature size exceeded reserved slot.");
            return 0;
        }
        NSMutableData *padded = [cmsBlob mutableCopy];
        [padded increaseLengthBy:(superLen - off3) - (uint32_t)cmsBlob.length];
        cmsBlob = padded;
    }

    superBlob = [NSMutableData dataWithCapacity:superLen];
    append_be32(superBlob, 0xfade0cc0);
    append_be32(superBlob, superLen);
    append_be32(superBlob, blobCount);
    append_be32(superBlob, 0x00000000); append_be32(superBlob, off0);
    append_be32(superBlob, 0x00000002); append_be32(superBlob, off1);
    append_be32(superBlob, 0x00001000); append_be32(superBlob, off2);
    append_be32(superBlob, 0x00010000); append_be32(superBlob, off3);
    [superBlob appendData:cdSha1];
    [superBlob appendData:reqBlob];
    [superBlob appendData:cdSha256];
    [superBlob appendData:cmsBlob];
    [macho appendData:superBlob];

    // Atomic write: write to .swsign_tmp, verify, then rename() over original
    NSString *tmpPath = [pathStr stringByAppendingString:@".swsign_tmp"];
    NSError *wErr = nil;
    if (![macho writeToFile:tmpPath options:NSDataWritingAtomic error:&wErr]) {
        unlink(tmpPath.fileSystemRepresentation);
        set_str(err_out, err_cap, [NSString stringWithFormat:@"Could not write signed dylib: %@", wErr.localizedDescription ?: @"write error"]);
        return 0;
    }
    if (rename(tmpPath.fileSystemRepresentation, pathStr.fileSystemRepresentation) != 0) {
        unlink(tmpPath.fileSystemRepresentation);
        set_str(err_out, err_cap, @"Could not atomically replace game.dylib; original file was preserved.");
        return 0;
    }

    // Record signed state so signing is only needed once per game version or certificate change
    NSString *fp = dylib_fingerprint(dylib_path, thumb);
    if (fp.length) {
        [NSUserDefaults.standardUserDefaults setObject:fp forKey:dylib_state_key(title_id)];
    }
    return 1;
}
