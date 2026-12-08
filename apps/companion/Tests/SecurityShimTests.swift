import XCTest

/// Regression tests for shims/security/spssl.m and shims/security/spcssm.m, compiled directly on macOS and
/// run as standalone harnesses so CI catches policy-gate or context-lifetime regressions.
final class SecurityShimTests: XCTestCase {
    private static let repo = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .appending(path: "../../..")
        .standardizedFileURL

    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appending(path: "sp-security-shim-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    func testBroadRootCertificatePolicyGate() throws {
        let src = dir.appending(path: "spssl_test.m")
        let exe = dir.appending(path: "spssl_test")
        let code = #"""
        #import <Foundation/Foundation.h>
        #import <Security/Security.h>
        #include <assert.h>
        #include <stdatomic.h>

        static void sp_stub_log(const char *s) { (void)s; }
        #define SP_CALLER 0UL
        #include "shims/security/spssl.m"

        int main(void) {
            @autoreleasepool {
                NSString *rej = nil;
                SecPolicyRef sslServer = SecPolicyCreateSSL(true, NULL);
                SecPolicyRef sslPinned = SecPolicyCreateSSL(true, CFSTR("example.com"));
                SecPolicyRef sslClient = SecPolicyCreateSSL(false, NULL);
                SecPolicyRef x509 = SecPolicyCreateBasicX509();
                assert(sslServer && sslPinned && sslClient && x509);

                // Observed client query: unpinned server-auth SSL policy + all certs + returnRef.
                NSDictionary *q1 = @{
                    (__bridge id)kSecClass: (__bridge id)kSecClassCertificate,
                    (__bridge id)kSecMatchLimit: (__bridge id)kSecMatchLimitAll,
                    (__bridge id)kSecReturnRef: (__bridge id)kCFBooleanTrue,
                    (__bridge id)kSecMatchPolicy: (__bridge id)sslServer,
                };
                assert(sp_is_broad_root_query(q1, &rej) == YES && rej == nil);

                // With exact CFBoolean true kSecMatchTrustedOnly and empty kSecMatchSearchList.
                NSDictionary *q2 = @{
                    (__bridge id)kSecClass: (__bridge id)kSecClassCertificate,
                    (__bridge id)kSecMatchLimit: (__bridge id)kSecMatchLimitAll,
                    (__bridge id)kSecReturnRef: (__bridge id)kCFBooleanTrue,
                    (__bridge id)kSecMatchPolicy: (__bridge id)sslServer,
                    (__bridge id)kSecMatchTrustedOnly: (__bridge id)kCFBooleanTrue,
                    (__bridge id)kSecMatchSearchList: @[],
                };
                assert(sp_is_broad_root_query(q2, &rej) == YES && rej == nil);

                // Hostname-pinned SSL policy must be rejected.
                rej = nil;
                NSDictionary *q3 = @{
                    (__bridge id)kSecClass: (__bridge id)kSecClassCertificate,
                    (__bridge id)kSecMatchLimit: (__bridge id)kSecMatchLimitAll,
                    (__bridge id)kSecReturnRef: (__bridge id)kCFBooleanTrue,
                    (__bridge id)kSecMatchPolicy: (__bridge id)sslPinned,
                };
                assert(sp_is_broad_root_query(q3, &rej) == NO && [rej isEqualToString:@"kSecMatchPolicy"]);

                // Client-auth SSL policy must be rejected.
                rej = nil;
                NSDictionary *q4 = @{
                    (__bridge id)kSecClass: (__bridge id)kSecClassCertificate,
                    (__bridge id)kSecMatchLimit: (__bridge id)kSecMatchLimitAll,
                    (__bridge id)kSecReturnRef: (__bridge id)kCFBooleanTrue,
                    (__bridge id)kSecMatchPolicy: (__bridge id)sslClient,
                };
                assert(sp_is_broad_root_query(q4, &rej) == NO && [rej isEqualToString:@"kSecMatchPolicy"]);

                // Non-SSL BasicX509 policy must be rejected.
                rej = nil;
                NSDictionary *q5 = @{
                    (__bridge id)kSecClass: (__bridge id)kSecClassCertificate,
                    (__bridge id)kSecMatchLimit: (__bridge id)kSecMatchLimitAll,
                    (__bridge id)kSecReturnRef: (__bridge id)kCFBooleanTrue,
                    (__bridge id)kSecMatchPolicy: (__bridge id)x509,
                };
                assert(sp_is_broad_root_query(q5, &rej) == NO && [rej isEqualToString:@"kSecMatchPolicy"]);

                // Spoofed non-SecPolicy dictionary for kSecMatchPolicy must be rejected.
                rej = nil;
                NSDictionary *q6 = @{
                    (__bridge id)kSecClass: (__bridge id)kSecClassCertificate,
                    (__bridge id)kSecMatchLimit: (__bridge id)kSecMatchLimitAll,
                    (__bridge id)kSecReturnRef: (__bridge id)kCFBooleanTrue,
                    (__bridge id)kSecMatchPolicy: @{(__bridge id)kSecPolicyOid: (__bridge id)kSecPolicyAppleSSL},
                };
                assert(sp_is_broad_root_query(q6, &rej) == NO && [rej isEqualToString:@"kSecMatchPolicy"]);

                // Non-boolean kSecMatchTrustedOnly must be rejected.
                rej = nil;
                NSDictionary *q7 = @{
                    (__bridge id)kSecClass: (__bridge id)kSecClassCertificate,
                    (__bridge id)kSecMatchLimit: (__bridge id)kSecMatchLimitAll,
                    (__bridge id)kSecReturnRef: (__bridge id)kCFBooleanTrue,
                    (__bridge id)kSecMatchTrustedOnly: @(1),
                };
                assert(sp_is_broad_root_query(q7, &rej) == NO && [rej isEqualToString:@"kSecMatchTrustedOnly"]);

                // Unknown narrowing key must be rejected and reported as "(other)", never its raw name.
                rej = nil;
                NSDictionary *q8 = @{
                    (__bridge id)kSecClass: (__bridge id)kSecClassCertificate,
                    (__bridge id)kSecMatchLimit: (__bridge id)kSecMatchLimitAll,
                    (__bridge id)kSecReturnRef: (__bridge id)kCFBooleanTrue,
                    (__bridge id)kSecMatchPolicy: (__bridge id)sslServer,
                    @"unlisted_secret_key": @"val",
                };
                assert(sp_is_broad_root_query(q8, &rej) == NO && [rej isEqualToString:@"(other)"]);

                CFRelease(sslServer);
                CFRelease(sslPinned);
                CFRelease(sslClient);
                CFRelease(x509);
            }
            return 0;
        }
        """#
        try Data(code.utf8).write(to: src)
        try TestShell.check("/usr/bin/xcrun", [
            "clang", "-fobjc-arc", "-O1", "-I", Self.repo.path,
            "-framework", "Foundation", "-framework", "Security",
            src.path, "-o", exe.path,
        ], mergingStderr: true)
        try TestShell.check(exe.path, [], mergingStderr: true)
    }

    func testCssmCryptoAndConcurrentDelete() throws {
        let src = dir.appending(path: "spcssm_test.m")
        let exe = dir.appending(path: "spcssm_test")
        let code = #"""
        #import <Foundation/Foundation.h>
        #include <assert.h>
        #include <pthread.h>
        #include <stdatomic.h>

        static void sp_stub_log(const char *s) { (void)s; }
        #define SP_CALLER 0UL
        #define SP_SEC_LOG(...) do {} while (0)
        #include "shims/security/spcssm.m"

        static _Atomic int stop_race = 0;
        static _Atomic uint64_t shared_ctx = 0;

        static void *deleter_thread(void *arg) {
            (void)arg;
            while (!atomic_load(&stop_race)) {
                uint64_t h = atomic_load(&shared_ctx);
                if (h) sp_CSSM_DeleteContext((SP_CSSM_HANDLE)h);
            }
            return NULL;
        }

        int main(void) {
            // 1. PBKDF2 + AES-128-CBC round-trip.
            uint8_t salt_bytes[8] = {1, 2, 3, 4, 5, 6, 7, 8};
            SP_CSSM_DATA salt = {.Length = sizeof salt_bytes, .Data = salt_bytes};
            SP_CSSM_HANDLE dh = 0;
            assert(sp_CSSM_CSP_CreateDeriveKeyContext(1, SP_ALGID_PKCS5_PBKDF2, SP_ALGID_AES, 128,
                                                      NULL, NULL, 1000, &salt, NULL, &dh) == 0);
            uint8_t pass[] = "test-passphrase";
            SP_CSSM_PKCS5_PBKDF2_PARAMS params = {
                .Passphrase = {.Length = sizeof pass - 1, .Data = pass},
                .PseudoRandomFunction = 0,
            };
            SP_CSSM_DATA pdata = {.Length = sizeof params, .Data = (uint8_t *)&params};
            SP_CSSM_KEY key;
            assert(sp_CSSM_DeriveKey(dh, &pdata, 0, 0, NULL, NULL, &key) == 0);
            assert(key.KeyData.Length == 16 && key.KeyData.Data != NULL);
            assert(sp_CSSM_DeleteContext(dh) == 0);

            uint8_t iv_bytes[16] = {9};
            SP_CSSM_DATA iv = {.Length = sizeof iv_bytes, .Data = iv_bytes};
            SP_CSSM_HANDLE sh = 0;
            assert(sp_CSSM_CSP_CreateSymmetricContext(1, SP_ALGID_AES, SP_ALGMODE_CBC, NULL,
                                                      &key, &iv, SP_PADDING_PKCS7, NULL, &sh) == 0);
            uint8_t plain[] = "hello-cssm-roundtrip";
            SP_CSSM_DATA in = {.Length = sizeof plain - 1, .Data = plain};
            SP_CSSM_DATA enc = {0, NULL}, dec = {0, NULL};
            size_t enc_done = 0, dec_done = 0;
            assert(sp_CSSM_EncryptData(sh, &in, 1, &enc, 1, &enc_done, NULL) == 0);
            SP_CSSM_DATA enc_in = {.Length = enc_done, .Data = enc.Data};
            assert(sp_CSSM_DecryptData(sh, &enc_in, 1, &dec, 1, &dec_done, NULL) == 0);
            assert(dec_done == in.Length && memcmp(dec.Data, plain, in.Length) == 0);
            free(enc.Data);
            free(dec.Data);
            assert(sp_CSSM_DeleteContext(sh) == 0);

            // 2. Concurrent DeleteContext vs active EncryptData (no use-after-free).
            pthread_t t;
            assert(pthread_create(&t, NULL, deleter_thread, NULL) == 0);
            for (int iter = 0; iter < 500; iter++) {
                SP_CSSM_HANDLE h = 0;
                if (sp_CSSM_CSP_CreateSymmetricContext(1, SP_ALGID_AES, SP_ALGMODE_CBC, NULL,
                                                       &key, &iv, SP_PADDING_PKCS7, NULL, &h) == 0) {
                    atomic_store(&shared_ctx, (uint64_t)h);
                    SP_CSSM_DATA out = {0, NULL};
                    size_t done = 0;
                    if (sp_CSSM_EncryptData(h, &in, 1, &out, 1, &done, NULL) == 0) {
                        free(out.Data);
                    }
                    sp_CSSM_DeleteContext(h);
                }
            }
            atomic_store(&stop_race, 1);
            pthread_join(t, NULL);

            // 3. Full 32-slot table returns SPERR_MEMORY_ERROR on the 33rd context.
            SP_CSSM_HANDLE handles[32];
            for (int i = 0; i < 32; i++) {
                assert(sp_CSSM_CSP_CreateSymmetricContext(1, SP_ALGID_AES, SP_ALGMODE_CBC, NULL,
                                                          &key, &iv, SP_PADDING_PKCS7, NULL, &handles[i]) == 0);
            }
            SP_CSSM_HANDLE extra = 0;
            assert(sp_CSSM_CSP_CreateSymmetricContext(1, SP_ALGID_AES, SP_ALGMODE_CBC, NULL,
                                                      &key, &iv, SP_PADDING_PKCS7, NULL, &extra) == SPERR_MEMORY_ERROR);
            for (int i = 0; i < 32; i++) assert(sp_CSSM_DeleteContext(handles[i]) == 0);
            assert(sp_CSSM_FreeKey(1, NULL, &key, 0) == 0);
            return 0;
        }
        """#
        try Data(code.utf8).write(to: src)
        try TestShell.check("/usr/bin/xcrun", [
            "clang", "-O1", "-I", Self.repo.path,
            "-framework", "Foundation", "-framework", "Security",
            src.path, "-o", exe.path,
        ], mergingStderr: true)
        try TestShell.check(exe.path, [], mergingStderr: true)
    }
}
