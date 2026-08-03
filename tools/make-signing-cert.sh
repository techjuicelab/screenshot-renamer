#!/bin/zsh
# Create a local code-signing identity, once, so macOS stops asking for folder
# access after every build.
#
# Why this exists
# ---------------
# An ad-hoc signature has no identity, so the app's designated requirement is
# pinned to the code hash itself:
#
#   designated => identifier "com.example.app" and cdhash H"5b2dd127…"
#
# TCC stores that requirement alongside the permission you granted. Rebuild the
# app and the hash changes, the requirement no longer matches, and macOS decides
# it has never seen this app — so it asks again. Every build. Forever.
#
# Signing with a certificate moves the requirement off the hash:
#
#   designated => identifier "com.example.app" and certificate leaf = H"143c1589…"
#
# The certificate does not change when the code does, so the grant survives.
# Verified: two signatures of different binaries produced different CDHashes and
# byte-identical designated requirements.
#
# This is a *local* identity. It is not an Apple Developer ID, it will not
# satisfy Gatekeeper on anyone else's Mac, and it is not meant to. It exists so
# that one machine can rebuild its own tools without re-granting permissions.
#
# Usage:  ./tools/make-signing-cert.sh ["Identity Name"]
set -e

NAME="${1:-TechJuice Local Code Signing}"
KEYCHAIN="$HOME/Library/Keychains/login.keychain-db"

if security find-identity -v -p codesigning 2>/dev/null | grep -qF "$NAME"; then
  echo "이미 있습니다: $NAME"
  echo "빌드에 사용하려면: SIGN_IDENTITY=\"$NAME\" ./build.sh"
  exit 0
fi

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

cat > "$TMP/openssl.cnf" <<CONF
[req]
distinguished_name = dn
x509_extensions = v3
prompt = no
[dn]
CN = $NAME
[v3]
basicConstraints = critical,CA:false
keyUsage = critical,digitalSignature
extendedKeyUsage = critical,codeSigning
CONF

openssl req -x509 -newkey rsa:2048 -nodes -days 3650 \
  -keyout "$TMP/key.pem" -out "$TMP/cert.pem" -config "$TMP/openssl.cnf" 2>/dev/null

# macOS `security` cannot read a PKCS#12 written with OpenSSL 3 defaults — it
# reports "MAC verification failed (wrong password?)" even when the password is
# right. Pinning the older PBE and MAC algorithms is what makes the import work.
openssl pkcs12 -export -out "$TMP/id.p12" -inkey "$TMP/key.pem" -in "$TMP/cert.pem" \
  -passout pass:localsigning \
  -keypbe PBE-SHA1-3DES -certpbe PBE-SHA1-3DES -macalg sha1 2>/dev/null

echo "키체인에 가져오는 중…"
security import "$TMP/id.p12" -k "$KEYCHAIN" -P localsigning -T /usr/bin/codesign > /dev/null

# Without this the certificate imports but is not *valid for code signing*:
# `security find-identity -v -p codesigning` reports zero identities and
# codesign answers "no identity found". This step opens a password prompt.
echo "코드 서명 용도로 신뢰 설정 중 (로그인 암호를 물어봅니다)…"
security add-trusted-cert -r trustRoot -p codeSign -k "$KEYCHAIN" "$TMP/cert.pem"

if security find-identity -v -p codesigning | grep -qF "$NAME"; then
  echo
  echo "완료: $NAME"
  echo
  echo "다음 빌드에서 키체인 창이 한 번 뜹니다:"
  echo "  codesign wants to access key \"id\" in your keychain"
  echo "  → [Always Allow] 를 누르고 로그인 암호를 입력하세요."
  echo "     [Allow] 를 누르면 빌드할 때마다 같은 창이 다시 뜹니다."
  echo
  echo "그 뒤로는 ./build.sh 가 이 인증서로 서명하고, 폴더 접근 권한이 재빌드를 넘어 유지됩니다."
  echo "서명 주체가 바뀌므로 앱 첫 실행에서만 폴더 접근을 한 번 더 물어봅니다."
else
  echo "실패: 인증서를 만들었지만 코드 서명용으로 인식되지 않습니다." >&2
  exit 1
fi
