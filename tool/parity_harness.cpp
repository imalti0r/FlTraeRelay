// parity_harness.cpp - 调用上游真实 C++ 实现，输出基准值供 Dart 端比对。
// 编译：cl /std:c++20 /EHsc ... Crypto.cpp Json.cpp Saas.cpp Storage.cpp Http.cpp parity_harness.cpp
#include "accounts/Saas.h"
#include "common/Crypto.h"
#include "common/Json.h"
#include <cstdio>
#include <cstring>
#include <iostream>
#include <stdexcept>
#include <string>

static void emit(const std::string& key, const std::string& value) {
    std::cout << key << "\t" << value << "\n";
}

int main() {
    // 1. checkinDeviceId（真实 Crypto.cpp）
    const char* ids[] = {"abc", "1234567890",
                         "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef",
                         "user-with-dash_underscore", "ABCDEFG"};
    for (auto id : ids) {
        try {
            emit("checkin:" + std::string(id), crypto::checkinDeviceId(id));
        } catch (const std::exception& e) {
            emit("checkin:" + std::string(id), std::string("THROW:") + e.what());
        }
    }
    try {
        emit("checkin:", crypto::checkinDeviceId(""));
    } catch (const std::exception& e) {
        emit("checkin:", std::string("THROW:") + e.what());
    }

    // 2. base64（真实 Crypto.cpp）
    const char* samples[] = {"", "a", "ab", "abc", "abcd", "hello world"};
    for (auto s : samples) {
        emit("b64:" + std::string(s), crypto::base64Encode((const uint8_t*)s, std::strlen(s)));
    }

    // 3. saas::checkedHost（真实 Saas.cpp）
    const char* hosts[] = {
        "https://console.enterprise.trae.cn",
        "https://console.enterprise.trae.cn/",
        "https://console.enterprise.trae.cn///",
        "https://evil.example.com",
        "",
    };
    for (auto h : hosts) {
        try {
            emit("host:" + std::string(h), saas::checkedHost(h));
        } catch (const std::exception& e) {
            emit("host:" + std::string(h), std::string("THROW:") + e.what());
        }
    }

    // 4. saas::amountText / summary（真实 Saas.cpp）
    {
        Json u = Json::object();
        u.set("error", Json("boom"));
        emit("amt_err_personal", saas::amountText(u, false));
        emit("amt_err_paygo", saas::amountText(u, true));
        emit("sum_err", saas::summary(u));
    }
    {
        Json u = Json::object();
        u.set("planQuota", Json(1234.5678));
        emit("amt_num_personal", saas::amountText(u, false));
        emit("amt_num_paygo", saas::amountText(u, true));
        emit("sum_num", saas::summary(u));
    }
    {
        Json u = Json::object();
        u.set("planQuota", Json(0));
        emit("amt_zero_personal", saas::amountText(u, false));
        emit("sum_zero", saas::summary(u));
    }
    {
        Json u = Json::object();
        emit("amt_empty_personal", saas::amountText(u, false));
        emit("amt_empty_paygo", saas::amountText(u, true));
        emit("sum_empty", saas::summary(u));
    }
    return 0;
}
