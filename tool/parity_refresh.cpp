// parity_refresh.cpp - 用上游真实 token::exchangeToken 刷新本机凭据，
// 与 Dart 端比对请求体与结果，确认"刷新失败"是账号状态而非移植缺陷。
#include "accounts/Storage.h"
#include "accounts/TokenRefresh.h"
#include "common/Json.h"
#include <iostream>
#include <string>

int main() {
    auto editions = Storage::discoverEditions();
    std::cout << "editions=" << editions.size() << "\n";
    for (auto& ed : editions) {
        AuthData auth;
        std::string err;
        if (!Storage::readAuth(ed.userDir, auth, err)) {
            std::cout << "read_fail=" << err << "\n";
            continue;
        }
        std::cout << "userId=" << auth.userId << "\n";
        std::cout << "clientId=" << auth.clientId << "\n";
        std::cout << "host=" << auth.host << "\n";
        std::cout << "refreshTokenLen=" << auth.refreshToken.size() << "\n";
        std::cout << "expiredTs=" << auth.expiredTs << "\n";

        // 与 Dart 完全相同的请求体（逐字段打印，便于比对）
        Json body = Json::object();
        body.set("ClientID", Json(auth.clientId.empty() ? "ono9krqynydwx5" : auth.clientId));
        body.set("RefreshToken", Json(auth.refreshToken));
        body.set("ClientSecret", Json("-"));
        body.set("UserID", Json(auth.userId));
        std::cout << "body=" << body.dump() << "\n";

        auto rr = token::exchangeToken(auth);
        std::cout << "refresh_ok=" << (rr.ok ? 1 : 0) << "\n";
        std::cout << "refresh_error=" << rr.error << "\n";
    }
    return 0;
}
