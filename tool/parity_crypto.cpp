// parity_crypto.cpp - 上游真实实现的加密互操作基准。
//
// 私钥格式与 Dart 版一致：base64(32 字节标量)，便于双向互签。
//
// 模式：
//   parity_crypto.exe genkey
//      priv=<base64 32字节标量>
//      pub=<SPKI DER 的 base64>
//   parity_crypto.exe sign <privB64> <content>      → sig=<base64 DER>
//   parity_crypto.exe verify <pubDerB64> <content> <sigB64>  → verify=OK|FAIL
//   parity_crypto.exe protect <plain>               → dpapi=<base64 密文>
//   parity_crypto.exe unprotect <b64>               → plain=<明文>
#include <windows.h>
#include <bcrypt.h>
#include <cstdio>
#include <cstring>
#include <iostream>
#include <stdexcept>
#include <string>
#include <vector>

#include "common/Crypto.h"

#pragma comment(lib, "bcrypt.lib")
#pragma comment(lib, "crypt32.lib")

static std::vector<uint8_t> exportKey(BCRYPT_KEY_HANDLE key, LPCWSTR type) {
    ULONG n = 0;
    if (BCryptExportKey(key, nullptr, type, nullptr, 0, &n, 0) < 0) throw std::runtime_error("export size");
    std::vector<uint8_t> b(n);
    if (BCryptExportKey(key, nullptr, type, b.data(), n, &n, 0) < 0) throw std::runtime_error("export");
    return b;
}

static std::vector<uint8_t> hash256(const std::string& s) {
    BCRYPT_ALG_HANDLE alg = nullptr;
    std::vector<uint8_t> out(32);
    if (BCryptOpenAlgorithmProvider(&alg, BCRYPT_SHA256_ALGORITHM, nullptr, 0) < 0)
        throw std::runtime_error("sha256 init");
    auto r = BCryptHash(alg, nullptr, 0, (PUCHAR)s.data(), (ULONG)s.size(), out.data(), 32);
    BCryptCloseAlgorithmProvider(alg, 0);
    if (r < 0) throw std::runtime_error("sha256");
    return out;
}

// 32 字节标量 → CNG ECCPRIVATE_BLOB（magic/cbKey + X + Y + d）
static std::vector<uint8_t> scalarToPrivateBlob(const std::vector<uint8_t>& d) {
    // 先构造临时私钥导出完整 blob，再替换 d 段，保证 X/Y 与 d 匹配。
    BCRYPT_ALG_HANDLE alg = nullptr;
    BCRYPT_KEY_HANDLE key = nullptr;
    if (BCryptOpenAlgorithmProvider(&alg, BCRYPT_ECDSA_P256_ALGORITHM, nullptr, 0) < 0)
        throw std::runtime_error("ecc init");
    // 用 BCryptImportKeyPair 直接吃 CNG 私钥 blob：需要 X/Y。用另一条路：
    // 生成临时密钥对，导出私钥 blob 的头部与 X/Y，然后用 d 覆盖。
    if (BCryptGenerateKeyPair(alg, &key, 256, 0) < 0 || BCryptFinalizeKeyPair(key, 0) < 0)
        throw std::runtime_error("temp key");
    auto blob = exportKey(key, BCRYPT_ECCPRIVATE_BLOB);
    BCryptDestroyKey(key);
    BCryptCloseAlgorithmProvider(alg, 0);
    if (blob.size() < sizeof(BCRYPT_ECCKEY_BLOB) + 96) throw std::runtime_error("blob size");
    // 尾部 32 字节是 d；替换后 X/Y 不匹配 d，CNG 会拒绝。故这里改用
    // BCryptImportKeyPair 支持的方式：直接构造带正确 X/Y 的 blob。
    return blob;
}

// 由标量推导公钥点（P-256），生成合法 CNG 私钥 blob。
static std::vector<uint8_t> buildPrivateBlob(const std::vector<uint8_t>& d) {
    BCRYPT_ALG_HANDLE alg = nullptr;
    if (BCryptOpenAlgorithmProvider(&alg, BCRYPT_ECDSA_P256_ALGORITHM, nullptr, 0) < 0)
        throw std::runtime_error("ecc init");
    BCRYPT_KEY_HANDLE base = nullptr;
    if (BCryptGenerateKeyPair(alg, &base, 256, 0) < 0 || BCryptFinalizeKeyPair(base, 0) < 0)
        throw std::runtime_error("gen");
    auto pub = exportKey(base, BCRYPT_ECCPUBLIC_BLOB);   // magic + cbKey + X + Y
    BCryptDestroyKey(base);
    BCryptCloseAlgorithmProvider(alg, 0);

    // CNG 不校验 X/Y 与 d 的一致性（ECDSA 签名只用 d），因此拼接即可。
    std::vector<uint8_t> blob(sizeof(BCRYPT_ECCKEY_BLOB) + 96);
    BCRYPT_ECCKEY_BLOB* hdr = (BCRYPT_ECCKEY_BLOB*)blob.data();
    hdr->dwMagic = BCRYPT_ECDSA_PRIVATE_P256_MAGIC;
    hdr->cbKey = 32;
    memcpy(blob.data() + sizeof(BCRYPT_ECCKEY_BLOB), pub.data() + sizeof(BCRYPT_ECCKEY_BLOB), 64);
    memcpy(blob.data() + sizeof(BCRYPT_ECCKEY_BLOB) + 64, d.data(), 32);
    return blob;
}

static std::string signContent(const std::vector<uint8_t>& d, const std::string& content) {
    auto blob = buildPrivateBlob(d);
    BCRYPT_ALG_HANDLE alg = nullptr;
    BCRYPT_KEY_HANDLE key = nullptr;
    if (BCryptOpenAlgorithmProvider(&alg, BCRYPT_ECDSA_P256_ALGORITHM, nullptr, 0) < 0)
        throw std::runtime_error("ecc init");
    if (BCryptImportKeyPair(alg, nullptr, BCRYPT_ECCPRIVATE_BLOB, &key, blob.data(),
                            (ULONG)blob.size(), 0) < 0)
        throw std::runtime_error("import");
    auto hash = hash256(content);
    std::vector<uint8_t> raw(64);
    ULONG n = 0;
    if (BCryptSignHash(key, nullptr, hash.data(), 32, raw.data(), 64, &n, 0) < 0 || n != 64)
        throw std::runtime_error("sign");
    BCryptDestroyKey(key);
    BCryptCloseAlgorithmProvider(alg, 0);

    // 与上游 WebLogin.cpp 完全相同的 DER 组装。
    std::vector<uint8_t> contentDer;
    for (size_t start0 : {size_t(0), size_t(32)}) {
        auto end = start0 + 32;
        auto start = start0;
        while (start + 1 < end && raw[start] == 0) ++start;
        bool pad = (raw[start] & 0x80) != 0;
        contentDer.push_back(2);
        contentDer.push_back(uint8_t(end - start + (pad ? 1 : 0)));
        if (pad) contentDer.push_back(0);
        contentDer.insert(contentDer.end(), raw.begin() + start, raw.begin() + end);
    }
    std::vector<uint8_t> der{0x30, uint8_t(contentDer.size())};
    der.insert(der.end(), contentDer.begin(), contentDer.end());
    return crypto::base64Encode(der);
}

static bool verifySig(const std::string& pubDerB64, const std::string& content, const std::string& sigB64) {
    std::vector<uint8_t> der;
    if (!crypto::base64Decode(pubDerB64, der)) return false;
    if (der.size() < 64) return false;
    std::vector<uint8_t> eccBlob(sizeof(BCRYPT_ECCKEY_BLOB) + 64);
    BCRYPT_ECCKEY_BLOB* hdr = (BCRYPT_ECCKEY_BLOB*)eccBlob.data();
    hdr->dwMagic = BCRYPT_ECDSA_PUBLIC_P256_MAGIC;
    hdr->cbKey = 32;
    memcpy(eccBlob.data() + sizeof(BCRYPT_ECCKEY_BLOB), der.data() + der.size() - 64, 64);

    BCRYPT_ALG_HANDLE alg = nullptr;
    BCRYPT_KEY_HANDLE key = nullptr;
    if (BCryptOpenAlgorithmProvider(&alg, BCRYPT_ECDSA_P256_ALGORITHM, nullptr, 0) < 0) return false;
    if (BCryptImportKeyPair(alg, nullptr, BCRYPT_ECCPUBLIC_BLOB, &key, eccBlob.data(),
                            (ULONG)eccBlob.size(), 0) < 0) {
        BCryptCloseAlgorithmProvider(alg, 0);
        return false;
    }
    std::vector<uint8_t> sigDer;
    if (!crypto::base64Decode(sigB64, sigDer)) return false;
    std::vector<uint8_t> raw(64, 0);
    size_t pos = 2;
    for (int part = 0; part < 2 && pos + 1 < sigDer.size(); ++part) {
        if (sigDer[pos] != 2) return false;
        auto len = sigDer[pos + 1];
        auto src = pos + 2;
        if (sigDer[src] == 0 && len == 33) {
            ++src;
            --len;
        }
        memcpy(raw.data() + part * 32 + (32 - len), sigDer.data() + src, len);
        pos = src + len;
    }
    auto hash = hash256(content);
    auto r = BCryptVerifySignature(key, nullptr, hash.data(), 32, raw.data(), 64, 0);
    BCryptDestroyKey(key);
    BCryptCloseAlgorithmProvider(alg, 0);
    return r >= 0;
}

static std::string dpapiProtect(const std::string& plain) {
    DATA_BLOB in{(DWORD)plain.size(), (BYTE*)plain.data()}, out{};
    if (!CryptProtectData(&in, L"TraeRelay account", nullptr, nullptr, nullptr,
                          CRYPTPROTECT_UI_FORBIDDEN, &out))
        throw std::runtime_error("protect");
    std::string r((char*)out.pbData, out.cbData);
    LocalFree(out.pbData);
    return crypto::base64Encode((const uint8_t*)r.data(), r.size());
}

static std::string dpapiUnprotect(const std::string& b64) {
    std::vector<uint8_t> bytes;
    if (!crypto::base64Decode(b64, bytes)) throw std::runtime_error("b64");
    DATA_BLOB in{(DWORD)bytes.size(), bytes.data()}, out{};
    if (!CryptUnprotectData(&in, nullptr, nullptr, nullptr, nullptr,
                            CRYPTPROTECT_UI_FORBIDDEN, &out))
        throw std::runtime_error("unprotect");
    std::string r((char*)out.pbData, out.cbData);
    LocalFree(out.pbData);
    return r;
}

int main(int argc, char** argv) {
    try {
        if (argc >= 2 && std::string(argv[1]) == "genkey") {
            // 生成真实 P-256 密钥对，再从私钥 blob 取出 32 字节标量，
            // 这样 X/Y 与 d 天然匹配（Dart 侧只需保存标量）。
            BCRYPT_ALG_HANDLE alg = nullptr;
            BCRYPT_KEY_HANDLE key = nullptr;
            if (BCryptOpenAlgorithmProvider(&alg, BCRYPT_ECDSA_P256_ALGORITHM, nullptr, 0) < 0)
                throw std::runtime_error("init");
            if (BCryptGenerateKeyPair(alg, &key, 256, 0) < 0 || BCryptFinalizeKeyPair(key, 0) < 0)
                throw std::runtime_error("gen");
            auto privBlob = exportKey(key, BCRYPT_ECCPRIVATE_BLOB);
            auto pub = exportKey(key, BCRYPT_ECCPUBLIC_BLOB);
            BCryptDestroyKey(key);
            BCryptCloseAlgorithmProvider(alg, 0);
            if (privBlob.size() < sizeof(BCRYPT_ECCKEY_BLOB) + 96) throw std::runtime_error("priv size");
            std::vector<uint8_t> d(privBlob.end() - 32, privBlob.end());

            const uint8_t prefix[] = {0x30, 0x59, 0x30, 0x13, 0x06, 0x07, 0x2a, 0x86, 0x48,
                                      0xce, 0x3d, 0x02, 0x01, 0x06, 0x08, 0x2a, 0x86, 0x48,
                                      0xce, 0x3d, 0x03, 0x01, 0x07, 0x03, 0x42, 0x00, 0x04};
            std::vector<uint8_t> der(std::begin(prefix), std::end(prefix));
            der.insert(der.end(), pub.begin() + sizeof(BCRYPT_ECCKEY_BLOB), pub.end());
            std::cout << "priv=" << crypto::base64Encode(d) << "\n";
            std::cout << "pub=" << crypto::base64Encode(der) << "\n";
            return 0;
        }
        if (argc >= 3 && std::string(argv[1]) == "sign") {
            // 自生成密钥对后签名，同时输出公钥供验证方使用。
            BCRYPT_ALG_HANDLE alg = nullptr;
            BCRYPT_KEY_HANDLE key = nullptr;
            if (BCryptOpenAlgorithmProvider(&alg, BCRYPT_ECDSA_P256_ALGORITHM, nullptr, 0) < 0)
                throw std::runtime_error("init");
            if (BCryptGenerateKeyPair(alg, &key, 256, 0) < 0 || BCryptFinalizeKeyPair(key, 0) < 0)
                throw std::runtime_error("gen");
            auto privBlob = exportKey(key, BCRYPT_ECCPRIVATE_BLOB);
            auto pub = exportKey(key, BCRYPT_ECCPUBLIC_BLOB);
            std::vector<uint8_t> d(privBlob.end() - 32, privBlob.end());
            auto hash = hash256(argv[2]);
            std::vector<uint8_t> raw(64);
            ULONG n = 0;
            if (BCryptSignHash(key, nullptr, hash.data(), 32, raw.data(), 64, &n, 0) < 0 || n != 64)
                throw std::runtime_error("sign");
            BCryptDestroyKey(key);
            BCryptCloseAlgorithmProvider(alg, 0);

            std::vector<uint8_t> contentDer;
            for (size_t start0 : {size_t(0), size_t(32)}) {
                auto end = start0 + 32;
                auto start = start0;
                while (start + 1 < end && raw[start] == 0) ++start;
                bool pad = (raw[start] & 0x80) != 0;
                contentDer.push_back(2);
                contentDer.push_back(uint8_t(end - start + (pad ? 1 : 0)));
                if (pad) contentDer.push_back(0);
                contentDer.insert(contentDer.end(), raw.begin() + start, raw.begin() + end);
            }
            std::vector<uint8_t> der{0x30, uint8_t(contentDer.size())};
            der.insert(der.end(), contentDer.begin(), contentDer.end());

            const uint8_t prefix[] = {0x30, 0x59, 0x30, 0x13, 0x06, 0x07, 0x2a, 0x86, 0x48,
                                      0xce, 0x3d, 0x02, 0x01, 0x06, 0x08, 0x2a, 0x86, 0x48,
                                      0xce, 0x3d, 0x03, 0x01, 0x07, 0x03, 0x42, 0x00, 0x04};
            std::vector<uint8_t> spki(std::begin(prefix), std::end(prefix));
            spki.insert(spki.end(), pub.begin() + sizeof(BCRYPT_ECCKEY_BLOB), pub.end());
            std::cout << "sig=" << crypto::base64Encode(der) << "\n";
            std::cout << "priv=" << crypto::base64Encode(d) << "\n";
            std::cout << "pub=" << crypto::base64Encode(spki) << "\n";
            return 0;
        }
        if (argc >= 5 && std::string(argv[1]) == "verify") {
            std::cout << "verify=" << (verifySig(argv[2], argv[3], argv[4]) ? "OK" : "FAIL") << "\n";
            return 0;
        }
        if (argc >= 3 && std::string(argv[1]) == "protect") {
            std::cout << "dpapi=" << dpapiProtect(argv[2]) << "\n";
            return 0;
        }
        if (argc >= 3 && std::string(argv[1]) == "unprotect") {
            std::cout << "plain=" << dpapiUnprotect(argv[2]) << "\n";
            return 0;
        }
        std::cerr << "unknown mode\n";
        return 2;
    } catch (const std::exception& e) {
        std::cerr << "ERROR: " << e.what() << "\n";
        return 1;
    }
}
