// C interface between KTerm's Swift code and zsign (MIT, https://github.com/zhlynn/zsign).
// zsign signs one Mach-O in place. The certificate, its password, and the provisioning
// profile come from memory (see scripts/zsign.patch), so they are never written to a file.
//
// scripts/zsign.patch also stops zsign from writing an entitlements blob in the signature
// of a library. iOS 26/27 refuses a library whose signature has that blob, even an empty one.
// Signing uses one SHA256 CodeDirectory (no legacy SHA1 alternate): modern iOS rejects the
// dual SHA1+SHA256 signature. zsign uses 4 KB code pages, which iOS accepts for a library.

#include <unistd.h>
#include <fcntl.h>
#include <string.h>
#include <stdio.h>
#include <algorithm>
#include <string>
#include <vector>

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
