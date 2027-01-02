// C interface between KTerm's Swift code and zsign (MIT, https://github.com/zhlynn/zsign).
// zsign signs one Mach-O in place. The certificate, its password, and the provisioning
// profile come from memory (see scripts/zsign.patch), so they are never written to a file.
//
// scripts/zsign.patch also stops zsign from writing an entitlements blob in the signature
// of a library. iOS 26/27 refuses a library whose signature has that blob, even an empty one.
// Signing uses one SHA256 CodeDirectory (no legacy SHA1 alternate): modern iOS rejects the
// dual SHA1+SHA256 signature. The patched zsign uses the arm64 16 KB code pages.

#include <unistd.h>
#include <fcntl.h>
#include <string.h>
#include <stdio.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <algorithm>
#include <string>
#include <vector>

#include <openssl/bio.h>
#include <openssl/cms.h>
#include <openssl/evp.h>
#include <openssl/pkcs12.h>
#include <openssl/provider.h>
#include <openssl/x509.h>

#include "common.h"
#include "macho.h"
#include "openssl.h"

static void SetError(char *err, size_t errlen, const std::string &msg) {
    if (err == NULL || errlen == 0) {
        return;
    }
    size_t n = msg.size();
    if (n >= errlen) {
        n = errlen - 1;
    }
    memcpy(err, msg.data(), n);
    err[n] = '\0';
}

static std::string CleanLog(const std::string &raw) {
    std::string out;
    size_t start = 0;
    while (start < raw.size()) {
        size_t end = raw.find('\n', start);
        if (end == std::string::npos) {
            end = raw.size();
        }
        std::string line = raw.substr(start, end - start);
        while (!line.empty() && (line.back() == '\r' || line.back() == ' ')) {
            line.pop_back();
        }
        while (line.rfind(">>> ", 0) == 0) {
            line.erase(0, 4);
        }
        if (!line.empty()) {
            if (!out.empty()) {
                out += "\n";
            }
            out += line;
        }
        start = end + 1;
    }
    return out;
}

// zsign writes its warnings and errors to fd 1. Send them to a pipe while it runs.
static int g_captureRead = -1;
static int g_savedStdout = -1;

static void CaptureBegin() {
    int fds[2] = {-1, -1};
    if (pipe(fds) != 0) {
        return;
    }
    fflush(stdout);
    g_savedStdout = dup(1);
    dup2(fds[1], 1);
    close(fds[1]);
    g_captureRead = fds[0];
}

static std::string CaptureEnd() {
    std::string out;
    if (g_captureRead < 0) {
        return out;
    }
    fflush(stdout);
    if (g_savedStdout >= 0) {
        dup2(g_savedStdout, 1);
        close(g_savedStdout);
        g_savedStdout = -1;
    }
    int flags = fcntl(g_captureRead, F_GETFL, 0);
    if (flags >= 0) {
        fcntl(g_captureRead, F_SETFL, flags | O_NONBLOCK);
    }
    char buf[1024];
    ssize_t n;
    while ((n = read(g_captureRead, buf, sizeof(buf))) > 0) {
        out.append(buf, (size_t)n);
    }
    close(g_captureRead);
    g_captureRead = -1;
    return out;
}

// Checks that the .p12 opens with the password and holds a certificate that the app's
// provisioning profile lists. No files are written. Returns 0 on success.
extern "C" int kterm_zsign_check(const void *p12, size_t p12_len, const char *password,
                                 const void *profile, size_t profile_len,
                                 char *err, size_t errlen) {
    if (err != NULL && errlen > 0) {
        err[0] = '\0';
    }
    if (p12 == NULL || p12_len == 0 || profile == NULL || profile_len == 0) {
        SetError(err, errlen, "Missing certificate data or provisioning profile.");
        return 1;
    }
    ZLog::SetLogLever(ZLog::E_WARN);
    std::string p12Data((const char *)p12, p12_len);
    std::string profileData((const char *)profile, profile_len);
    int rc = 1;
    CaptureBegin();
    {
        ZSignAsset asset;
        if (asset.InitData("", p12Data, profileData, "", password ? password : "", false, true, true)) {
            rc = 0;
        }
    }
    std::string log = CleanLog(CaptureEnd());
    std::fill(p12Data.begin(), p12Data.end(), 0);
    if (rc != 0) {
        SetError(err, errlen, log.empty() ? "The certificate did not match the app's provisioning profile." : log);
    }
    return rc;
}

// Describes the imported certificate and the app's provisioning profile, for `cert`.
// Returns 0 on success.
extern "C" int kterm_zsign_identity_info(const void *p12, size_t p12_len, const char *password,
                                         const void *profile, size_t profile_len,
                                         char *out, size_t outlen) {
    if (out != NULL && outlen > 0) {
        out[0] = '\0';
    }
    if (p12 == NULL || p12_len == 0 || profile == NULL || profile_len == 0) {
        SetError(out, outlen, "Missing certificate data or provisioning profile.");
        return 1;
    }
    ZLog::SetLogLever(ZLog::E_WARN);
    std::string p12Data((const char *)p12, p12_len);
    std::string profileData((const char *)profile, profile_len);
    int rc = 1;
    CaptureBegin();
    {
        ZSignAsset asset;
        if (asset.InitData("", p12Data, profileData, "", password ? password : "", false, true, true)) {
            std::string text = "team=" + asset.m_strTeamId +
                               " profile-app-id=" + asset.m_strApplicationId +
                               " cert-cn=" + asset.m_strSubjectCN;
            SetError(out, outlen, text);
            rc = 0;
        }
    }
    std::string log = CleanLog(CaptureEnd());
    std::fill(p12Data.begin(), p12Data.end(), 0);
    if (rc != 0) {
        SetError(out, outlen, log.empty() ? "Could not read the certificate or provisioning profile." : log);
    }
    return rc;
}

static uint32_t ReadLE32(const uint8_t *p) {
    return (uint32_t)p[0]
        | ((uint32_t)p[1] << 8)
        | ((uint32_t)p[2] << 16)
        | ((uint32_t)p[3] << 24);
}

static uint32_t ReadBE32(const uint8_t *p) {
    return ((uint32_t)p[0] << 24)
        | ((uint32_t)p[1] << 16)
        | ((uint32_t)p[2] << 8)
        | (uint32_t)p[3];
}

static uint64_t ReadBE64(const uint8_t *p) {
    return ((uint64_t)ReadBE32(p) << 32) | (uint64_t)ReadBE32(p + 4);
}

static void EnsureOpenSSLProviders() {
    static const bool loaded = []() {
        OSSL_PROVIDER_load(NULL, "default");
        OSSL_PROVIDER_load(NULL, "legacy");
        return true;
    }();
    (void)loaded;
}

struct BioGuard {
    BIO *p;
    explicit BioGuard(BIO *bio) : p(bio) {}
    ~BioGuard() { if (p != NULL) { BIO_free(p); } }
};

struct CmsGuard {
    CMS_ContentInfo *p;
    explicit CmsGuard(CMS_ContentInfo *cms) : p(cms) {}
    ~CmsGuard() { if (p != NULL) { CMS_ContentInfo_free(p); } }
};

struct MdCtxGuard {
    EVP_MD_CTX *p;
    explicit MdCtxGuard(EVP_MD_CTX *ctx) : p(ctx) {}
    ~MdCtxGuard() { if (p != NULL) { EVP_MD_CTX_free(p); } }
};

struct X509Guard {
    X509 *p;
    explicit X509Guard(X509 *cert) : p(cert) {}
    ~X509Guard() { if (p != NULL) { X509_free(p); } }
};

// Loads the leaf certificate and private key from a .p12 in memory. The private
// key is not needed to check a signature, so it is freed right away.
static X509 *LoadCertificateFromP12(const void *p12, size_t p12_len, const char *password) {
    if (p12_len == 0 || p12_len > (size_t)INT_MAX) {
        return NULL;
    }
    EnsureOpenSSLProviders();
    BIO *bio = BIO_new_mem_buf(p12, (int)p12_len);
    if (bio == NULL) {
        return NULL;
    }
    PKCS12 *blob = d2i_PKCS12_bio(bio, NULL);
    BIO_free(bio);
    if (blob == NULL) {
        return NULL;
    }
    EVP_PKEY *key = NULL;
    X509 *cert = NULL;
    STACK_OF(X509) *chain = NULL;
    int ok = PKCS12_parse(blob, password != NULL ? password : "", &key, &cert, &chain);
    PKCS12_free(blob);
    EVP_PKEY_free(key);
    if (chain != NULL) {
        sk_X509_pop_free(chain, X509_free);
    }
    if (ok != 1 || cert == NULL) {
        X509_free(cert);
        return NULL;
    }
    return cert;
}

// Checks the embedded Mach-O code signature against its own code directory,
// then verifies the CMS signature over that directory and that it was made by
// `cert`. Returns NULL when the signature is valid, or a short reason.
static const char *VerifyMachOSignature(const uint8_t *bytes, size_t fileSize, X509 *cert) {
    if (fileSize < 32 || ReadLE32(bytes) != MH_MAGIC_64) {
        return "not a 64-bit Mach-O file";
    }
    uint32_t ncmds = ReadLE32(bytes + 16);
    uint32_t sizeofcmds = ReadLE32(bytes + 20);
    uint64_t commandsEnd64 = 32ull + sizeofcmds;
    if (commandsEnd64 > fileSize) {
        return "truncated Mach-O load commands";
    }
    size_t commandsEnd = (size_t)commandsEnd64;
    size_t offset = 32;
    bool foundSignature = false;
    uint32_t dataoff = 0;
    uint32_t datasize = 0;
    for (uint32_t i = 0; i < ncmds; i++) {
        if (offset + 8 > commandsEnd) {
            return "truncated Mach-O load commands";
        }
        uint32_t cmd = ReadLE32(bytes + offset);
        uint32_t cmdsize = ReadLE32(bytes + offset + 4);
        if (cmdsize < 8 || cmdsize > commandsEnd - offset) {
            return "truncated Mach-O load commands";
        }
        if (cmd == LC_CODE_SIGNATURE) {
            if (cmdsize < 16 || foundSignature) {
                return "invalid code signature load command";
            }
            dataoff = ReadLE32(bytes + offset + 8);
            datasize = ReadLE32(bytes + offset + 12);
            foundSignature = true;
        }
        offset += cmdsize;
    }
    if (!foundSignature) {
        return "not signed";
    }
    if (dataoff < 32 || datasize < 12 || dataoff > fileSize || datasize > fileSize - dataoff) {
        return "invalid code signature";
    }

    const uint8_t *sig = bytes + dataoff;
    if (ReadBE32(sig) != CSMAGIC_EMBEDDED_SIGNATURE) {
        return "invalid code signature";
    }
    uint32_t sigLength = ReadBE32(sig + 4);
    uint32_t sigCount = ReadBE32(sig + 8);
    if (sigLength < 12 || sigLength > datasize || sigCount == 0 || sigCount > 64) {
        return "invalid code signature";
    }
    uint64_t indexEnd = 12ull + (uint64_t)sigCount * 8ull;
    if (indexEnd > sigLength) {
        return "invalid code signature";
    }

    const uint8_t *codeDirectory = NULL;
    size_t codeDirectorySize = 0;
    const uint8_t *alternateDirectory = NULL;
    size_t alternateDirectorySize = 0;
    const uint8_t *requirementsBlob = NULL;
    size_t requirementsSize = 0;
    const uint8_t *entitlementsBlob = NULL;
    size_t entitlementsSize = 0;
    const uint8_t *derEntitlementsBlob = NULL;
    size_t derEntitlementsSize = 0;
    const uint8_t *cmsBlob = NULL;
    size_t cmsSize = 0;

    for (uint32_t i = 0; i < sigCount; i++) {
        const uint8_t *entry = sig + 12 + i * 8;
        uint32_t type = ReadBE32(entry);
        uint32_t blobOffset = ReadBE32(entry + 4);
        if (blobOffset < indexEnd || blobOffset > sigLength || sigLength - blobOffset < 8) {
            return "invalid code signature";
        }
        uint32_t blobLength = ReadBE32(sig + blobOffset + 4);
        if (blobLength < 8 || blobLength > sigLength - blobOffset) {
            return "invalid code signature";
        }
        const uint8_t *blob = sig + blobOffset;
        size_t size = blobLength;
        if (type >= CSSLOT_ALTERNATE_CODEDIRECTORIES && type < CSSLOT_ALTERNATE_CODEDIRECTORY_LIMIT) {
            if (alternateDirectory == NULL) {
                alternateDirectory = blob;
                alternateDirectorySize = size;
            }
            continue;
        }
        switch (type) {
            case CSSLOT_CODEDIRECTORY:
                if (codeDirectory != NULL) { return "invalid code signature"; }
                codeDirectory = blob;
                codeDirectorySize = size;
                break;
            case CSSLOT_REQUIREMENTS:
                if (requirementsBlob != NULL) { return "invalid code signature"; }
                requirementsBlob = blob;
                requirementsSize = size;
                break;
            case CSSLOT_ENTITLEMENTS:
                if (entitlementsBlob != NULL) { return "invalid code signature"; }
                entitlementsBlob = blob;
                entitlementsSize = size;
                break;
            case CSSLOT_DER_ENTITLEMENTS:
                if (derEntitlementsBlob != NULL) { return "invalid code signature"; }
                derEntitlementsBlob = blob;
                derEntitlementsSize = size;
                break;
            case CSSLOT_SIGNATURESLOT:
                if (cmsBlob != NULL) { return "invalid code signature"; }
                cmsBlob = blob;
                cmsSize = size;
                break;
            default:
                break;
        }
    }
    if (codeDirectory == NULL) {
        codeDirectory = alternateDirectory;
        codeDirectorySize = alternateDirectorySize;
    }
    if (codeDirectory == NULL || cmsBlob == NULL) {
        return "signature is incomplete";
    }
    if (codeDirectorySize < 44 || ReadBE32(codeDirectory) != CSMAGIC_CODEDIRECTORY) {
        return "invalid code directory";
    }
    uint32_t cdLength = ReadBE32(codeDirectory + 4);
    if (cdLength != codeDirectorySize) {
        return "invalid code directory";
    }
    uint32_t version = ReadBE32(codeDirectory + 8);
    size_t headerSize = 44;
    if (version >= 0x20100) { headerSize = 48; }
    if (version >= 0x20200) { headerSize = 52; }
    if (version >= 0x20300) { headerSize = 64; }
    if (version >= 0x20400) { headerSize = 88; }
    if (codeDirectorySize < headerSize) {
        return "invalid code directory";
    }
    uint32_t hashOffset = ReadBE32(codeDirectory + 16);
    uint32_t nSpecialSlots = ReadBE32(codeDirectory + 24);
    uint32_t nCodeSlots = ReadBE32(codeDirectory + 28);
    uint64_t codeLimit = ReadBE32(codeDirectory + 32);
    if (version >= 0x20300) {
        uint64_t codeLimit64 = ReadBE64(codeDirectory + 56);
        if (codeLimit64 != 0) { codeLimit = codeLimit64; }
    }
    uint8_t hashSize = codeDirectory[36];
    uint8_t hashType = codeDirectory[37];
    uint8_t pageSizeLog = codeDirectory[39];
    if (codeLimit == 0 || codeLimit > dataoff || codeLimit > fileSize) {
        return "invalid code directory";
    }
    const EVP_MD *md = NULL;
    if (hashType == CS_HASHTYPE_SHA256 && hashSize == 32) {
        md = EVP_sha256();
    } else if (hashType == CS_HASHTYPE_SHA1 && hashSize == 20) {
        md = EVP_sha1();
    } else {
        return "unsupported code directory hash";
    }
    if (pageSizeLog > 30) {
        return "invalid code directory";
    }
    uint64_t pageSize = pageSizeLog == 0 ? codeLimit : (1ull << pageSizeLog);
    if (pageSize == 0) {
        return "invalid code directory";
    }
    uint64_t expectedCodeSlots = (codeLimit + pageSize - 1) / pageSize;
    if (nCodeSlots == 0 || expectedCodeSlots != nCodeSlots) {
        return "invalid code directory";
    }
    if (hashOffset < headerSize
        || (uint64_t)nSpecialSlots * hashSize > hashOffset
        || (uint64_t)hashOffset + (uint64_t)nCodeSlots * hashSize > codeDirectorySize) {
        return "invalid code directory";
    }

    MdCtxGuard mdctx(EVP_MD_CTX_new());
    if (mdctx.p == NULL) {
        return "could not verify the signature";
    }
    for (uint32_t i = 0; i < nCodeSlots; i++) {
        uint64_t start = (uint64_t)i * pageSize;
        uint64_t length = codeLimit - start;
        if (length > pageSize) { length = pageSize; }
        uint8_t digest[EVP_MAX_MD_SIZE];
        unsigned int digestLength = 0;
        if (EVP_DigestInit_ex(mdctx.p, md, NULL) != 1
            || EVP_DigestUpdate(mdctx.p, bytes + (size_t)start, (size_t)length) != 1
            || EVP_DigestFinal_ex(mdctx.p, digest, &digestLength) != 1
            || digestLength != hashSize) {
            return "could not verify the signature";
        }
        if (memcmp(digest, codeDirectory + hashOffset + (uint64_t)i * hashSize, hashSize) != 0) {
            return "file changed since it was signed";
        }
    }

    auto verifySpecialSlot = [&](uint32_t slot, const uint8_t *blob, size_t blobSize) -> bool {
        if (slot > nSpecialSlots) {
            return true;
        }
        const uint8_t *stored = codeDirectory + hashOffset - (uint64_t)slot * hashSize;
        if (blob == NULL) {
            for (uint32_t i = 0; i < hashSize; i++) {
                if (stored[i] != 0) { return false; }
            }
            return true;
        }
        uint8_t digest[EVP_MAX_MD_SIZE];
        unsigned int digestLength = 0;
        if (EVP_Digest(blob, blobSize, digest, &digestLength, md, NULL) != 1 || digestLength != hashSize) {
            return false;
        }
        return memcmp(stored, digest, hashSize) == 0;
    };
    if (!verifySpecialSlot(CSSLOT_REQUIREMENTS, requirementsBlob, requirementsSize)
        || !verifySpecialSlot(CSSLOT_ENTITLEMENTS, entitlementsBlob, entitlementsSize)
        || !verifySpecialSlot(CSSLOT_DER_ENTITLEMENTS, derEntitlementsBlob, derEntitlementsSize)) {
        return "signature data changed";
    }

    if (cmsSize < 16 || ReadBE32(cmsBlob) != CSMAGIC_BLOBWRAPPER
        || ReadBE32(cmsBlob + 4) != cmsSize) {
        return "invalid CMS signature";
    }
    size_t cmsDataSize = cmsSize - 8;
    if (cmsDataSize > (size_t)INT_MAX || codeDirectorySize > (size_t)INT_MAX) {
        return "invalid code signature";
    }
    BioGuard cmsBio(BIO_new_mem_buf(cmsBlob + 8, (int)cmsDataSize));
    if (cmsBio.p == NULL) {
        return "could not verify the signature";
    }
    CmsGuard cmsInfo(d2i_CMS_bio(cmsBio.p, NULL));
    if (cmsInfo.p == NULL) {
        return "invalid CMS signature";
    }
    BioGuard contentBio(BIO_new_mem_buf(codeDirectory, (int)codeDirectorySize));
    BioGuard outputBio(BIO_new(BIO_s_mem()));
    if (contentBio.p == NULL || outputBio.p == NULL) {
        return "could not verify the signature";
    }
    // Only trust the imported certificate: CMS_NOINTERN makes OpenSSL find the
    // signer certificate in this one-entry list instead of the embedded chain.
    STACK_OF(X509) *certs = sk_X509_new_null();
    if (certs == NULL || !sk_X509_push(certs, cert)) {
        if (certs != NULL) { sk_X509_free(certs); }
        return "could not verify the signature";
    }
    int verified = CMS_verify(cmsInfo.p, certs, NULL, contentBio.p, outputBio.p,
                              CMS_DETACHED | CMS_BINARY | CMS_NOINTERN | CMS_NO_SIGNER_CERT_VERIFY);
    sk_X509_free(certs);
    if (verified != 1) {
        return "signed with a different certificate or invalid CMS signature";
    }
    return NULL;
}

// Checks whether the Mach-O at `path` has a valid signature made by the
// certificate in the imported .p12. This is what lets KTerm skip signing an
// installed program again when neither the file nor the certificate changed.
// Returns 0 when the signature is valid and matches.
extern "C" int kterm_zsign_signature_matches(const char *path,
                                             const void *p12, size_t p12_len, const char *password,
                                             char *err, size_t errlen) {
    if (err != NULL && errlen > 0) {
        err[0] = '\0';
    }
    if (path == NULL || p12 == NULL || p12_len == 0) {
        SetError(err, errlen, "Missing file or certificate data.");
        return 1;
    }
    X509Guard cert(LoadCertificateFromP12(p12, p12_len, password));
    if (!cert.p) {
        SetError(err, errlen, "Could not read the signing certificate.");
        return 1;
    }
    int fd = open(path, O_RDONLY);
    if (fd < 0) {
        SetError(err, errlen, "Could not open the file.");
        return 1;
    }
    struct stat st;
    if (fstat(fd, &st) != 0 || !S_ISREG(st.st_mode) || st.st_size < 32
        || (uint64_t)st.st_size > (uint64_t)SIZE_MAX) {
        close(fd);
        SetError(err, errlen, "Could not read the file.");
        return 1;
    }
    size_t fileSize = (size_t)st.st_size;
    void *mapped = mmap(NULL, fileSize, PROT_READ, MAP_PRIVATE, fd, 0);
    close(fd);
    if (mapped == MAP_FAILED) {
        SetError(err, errlen, "Could not map the file.");
        return 1;
    }
    const char *problem = VerifyMachOSignature((const uint8_t *)mapped, fileSize, cert.p);
    munmap(mapped, fileSize);
    if (problem != NULL) {
        SetError(err, errlen, problem);
        return 1;
    }
    return 0;
}

// Signs the Mach-O at `path` in place. The caller must pass a copy and then write the
// signed bytes to a fresh file with write() before it loads the file (zsign writes through
// a shared writable mmap, and iOS will not load a file whose pages were mapped writable).
// Returns 0 on success.
extern "C" int kterm_zsign_sign(const char *path, const char *identifier,
                                const void *p12, size_t p12_len, const char *password,
                                const void *profile, size_t profile_len,
                                char *err, size_t errlen) {
    if (err != NULL && errlen > 0) {
        err[0] = '\0';
    }
    if (path == NULL || p12 == NULL || p12_len == 0 || profile == NULL || profile_len == 0) {
        SetError(err, errlen, "Missing file, certificate data, or provisioning profile.");
        return 1;
    }
    ZLog::SetLogLever(ZLog::E_WARN);
    std::string p12Data((const char *)p12, p12_len);
    std::string profileData((const char *)profile, profile_len);

    int rc = 1;
    CaptureBegin();
    {
        ZMachO macho;
        ZSignAsset asset;
        if (!macho.Init(path)) {
            ZLog::Error(">>> This file is not a Mach-O file that KTerm can sign.\n");
        } else if (!asset.InitData("", p12Data, profileData, "", password ? password : "", false, true, true)) {
            // InitData already logged the reason.
        } else {
            // A free-team local provisioning profile is matched by amfid using
            // <team>.<signature identifier> against application-identifier. Use the
            // profile's own identifier suffix so a renamed/resigned install still matches.
            std::string signIdentifier = identifier ? identifier : "";
            std::string prefix = asset.m_strTeamId + ".";
            if (!asset.m_strTeamId.empty()
                && asset.m_strApplicationId.compare(0, prefix.size(), prefix) == 0) {
                std::string fromProfile = asset.m_strApplicationId.substr(prefix.size());
                if (!fromProfile.empty()) {
                    signIdentifier = fromProfile;
                }
            }
            if (macho.Sign(&asset, true, signIdentifier, "", "", "")) {
                rc = 0; // Sign unmapped and wrote the file.
            }
        }
        if (rc != 0) {
            macho.Free();
        }
    }
    std::string log = CleanLog(CaptureEnd());
    std::fill(p12Data.begin(), p12Data.end(), 0);
    if (rc != 0) {
        SetError(err, errlen, log.empty() ? "zsign could not sign the dylib." : log);
    }
    return rc;
}
