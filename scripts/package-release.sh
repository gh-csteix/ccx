#!/usr/bin/env bash
# Builds, signs, verifies, and packages a public macOS release of CCX
# (Universal Binary arm64 + x86_64 by default, Hardened Runtime + secure timestamp).
#
# Usage:
#   scripts/package-release.sh [options]
#
# Options:
#   --arch <universal|arm64|x86_64>  Target architecture(s) (default: universal)
#   --sign-identity "<id>"           Code-signing identity name or SHA-1 hash
#                                    (default: auto-detect valid "Developer ID Application")
#   --adhoc                          Ad-hoc sign ("-") for local packaging only (no Gatekeeper)
#   --notarize <keychain-profile>    Submit to Apple notary service and staple .app/.dmg
#   --notarize-env                   Notarize and staple using credentials from a local .env file
#   --env-file <path>                Env file path for --notarize-env (default: <repo-root>/.env)
#   --sign-manifest-key <path>       Sign SHA256SUMS.txt with a local Ed25519 private key (0600/0400)
#                                    and emit SHA256SUMS.txt.sig (or set CCX_MANIFEST_SIGNING_KEY)
#   --out-dir <dir>                  Output directory for release artifacts (default: dist)
#   --no-dmg                         Skip DMG creation
#   --no-zip                         Skip ZIP creation
#   -h, --help                       Show this help text
#
# Notarized builds retain a private dSYM under .build/ for local symbolication.
# Publish only the release archives, checksum manifest and its signature.
#
# Host note: Keychain signing, hdiutil DMG creation, spctl, and notarization require an
# unsandboxed macOS host shell. Zero Team IDs or credentials are stored in this script.

set -euo pipefail

usage() {
  awk 'NR>1 { if (/^#/) { sub(/^# ?/, ""); print } else exit }' "$0"
}

ARCH_MODE="universal"
SIGN_IDENTITY_OVERRIDE=""
ADHOC=0
NOTARIZE_PROFILE=""
NOTARIZE_ENV=0
ENV_FILE_OVERRIDE=""
SIGN_MANIFEST_KEY="${CCX_MANIFEST_SIGNING_KEY:-}"
SIGN_MANIFEST_KEY_FROM_CLI=0
OUT_DIR="dist"
BUILD_DMG=1
BUILD_ZIP=1

while [[ $# -gt 0 ]]; do
  case "$1" in
    --arch)
      if [[ $# -lt 2 ]]; then
        echo "error: --arch requires a value (universal|arm64|x86_64)" >&2
        exit 2
      fi
      ARCH_MODE="$2"
      shift 2
      ;;
    --sign-identity)
      if [[ $# -lt 2 ]]; then
        echo "error: --sign-identity requires a value" >&2
        exit 2
      fi
      SIGN_IDENTITY_OVERRIDE="$2"
      shift 2
      ;;
    --adhoc)
      ADHOC=1
      shift
      ;;
    --notarize)
      if [[ $# -lt 2 || -z "$2" ]]; then
        echo "error: --notarize requires a notarytool keychain profile name" >&2
        exit 2
      fi
      NOTARIZE_PROFILE="$2"
      shift 2
      ;;
    --notarize-env)
      NOTARIZE_ENV=1
      shift
      ;;
    --env-file)
      if [[ $# -lt 2 || -z "$2" ]]; then
        echo "error: --env-file requires a file path" >&2
        exit 2
      fi
      ENV_FILE_OVERRIDE="$2"
      shift 2
      ;;
    --sign-manifest-key)
      if [[ $# -lt 2 || -z "$2" ]]; then
        echo "error: --sign-manifest-key requires a private key file path" >&2
        exit 2
      fi
      SIGN_MANIFEST_KEY="$2"
      SIGN_MANIFEST_KEY_FROM_CLI=1
      shift 2
      ;;
    --out-dir)
      if [[ $# -lt 2 ]]; then
        echo "error: --out-dir requires a directory path" >&2
        exit 2
      fi
      OUT_DIR="$2"
      shift 2
      ;;
    --no-dmg)
      BUILD_DMG=0
      shift
      ;;
    --no-zip)
      BUILD_ZIP=0
      shift
      ;;
    -h | --help)
      usage
      exit 0
      ;;
    *)
      echo "error: unknown option: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

case "$ARCH_MODE" in
  universal)
    XCODE_ARCHS="arm64 x86_64"
    XCODE_DESTINATION="generic/platform=macOS"
    ;;
  arm64)
    XCODE_ARCHS="arm64"
    XCODE_DESTINATION="platform=macOS,arch=arm64"
    ;;
  x86_64)
    XCODE_ARCHS="x86_64"
    XCODE_DESTINATION="platform=macOS,arch=x86_64"
    ;;
  *)
    echo "error: unsupported --arch '$ARCH_MODE' (expected universal, arm64, or x86_64)" >&2
    exit 2
    ;;
esac

if [[ "$ADHOC" -eq 1 && -n "$NOTARIZE_PROFILE" ]]; then
  echo "error: --notarize cannot be combined with --adhoc signing" >&2
  exit 2
fi

if [[ "$ADHOC" -eq 1 && "$NOTARIZE_ENV" -eq 1 ]]; then
  echo "error: --notarize-env cannot be combined with --adhoc signing" >&2
  exit 2
fi

if [[ "$NOTARIZE_ENV" -eq 1 && -n "$NOTARIZE_PROFILE" ]]; then
  echo "error: --notarize-env cannot be combined with --notarize" >&2
  exit 2
fi

if [[ -n "$ENV_FILE_OVERRIDE" && "$NOTARIZE_ENV" -eq 0 ]]; then
  echo "error: --env-file requires --notarize-env" >&2
  exit 2
fi

if [[ "$ADHOC" -eq 1 && -n "$SIGN_IDENTITY_OVERRIDE" ]]; then
  echo "error: --sign-identity cannot be combined with --adhoc" >&2
  exit 2
fi

ORIG_PWD="$PWD"
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

ENV_FILE=""
ENV_NOTARY_KEYCHAIN_PROFILE=""
ENV_APPLE_API_KEY_PATH=""
ENV_APPLE_API_KEY_ID=""
ENV_APPLE_API_ISSUER_ID=""
ENV_APPLE_ID=""
ENV_APPLE_APP_SPECIFIC_PASSWORD=""
ENV_APPLE_TEAM_ID=""
ENV_DEVELOPMENT_TEAM=""

NOTARIZE_MODE=""
NOTARIZE_MODE_LABEL=""
NOTARY_KEYCHAIN_PROFILE_RESOLVED=""
NOTARY_TEAM_ID_RESOLVED=""

load_notarize_env() {
  local env_file="$1"
  local env_perms line key val

  if [[ ! -f "$env_file" || -L "$env_file" ]]; then
    if [[ -L "$env_file" ]]; then
      echo "error: env file must not be a symlink: $env_file" >&2
    elif [[ ! -e "$env_file" ]]; then
      echo "error: env file not found: $env_file" >&2
    else
      echo "error: env file must be a regular file: $env_file" >&2
    fi
    exit 1
  fi

  if [[ ! -r "$env_file" ]]; then
    echo "error: env file is not readable: $env_file" >&2
    exit 1
  fi

  env_perms="$(stat -f '%Lp' "$env_file" 2>/dev/null || true)"
  if [[ "$env_perms" != "600" && "$env_perms" != "400" ]]; then
    echo "error: $env_file permissions (${env_perms:-unknown}) are too permissive; run: chmod 600 \"$env_file\"" >&2
    exit 1
  fi

  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line%$'\r'}"
    line="${line#"${line%%[![:space:]]*}"}"

    if [[ -z "$line" || "$line" == \#* ]]; then
      continue
    fi

    if [[ "$line" == export[[:space:]]* ]]; then
      line="${line#export}"
      line="${line#"${line%%[![:space:]]*}"}"
    fi

    if [[ "$line" != *=* ]]; then
      continue
    fi

    key="${line%%=*}"
    val="${line#*=}"

    key="${key%"${key##*[![:space:]]}"}"
    val="${val#"${val%%[![:space:]]*}"}"
    val="${val%"${val##*[![:space:]]}"}"

    local dq_re='^"([^"]*)"([[:space:]]*(#.*)?)?$'
    local sq_re="^'([^']*)'([[:space:]]*(#.*)?)?$"
    if [[ "$val" =~ $dq_re ]]; then
      val="${BASH_REMATCH[1]}"
    elif [[ "$val" =~ $sq_re ]]; then
      val="${BASH_REMATCH[1]}"
    else
      val="${val%%[[:space:]]#*}"
      val="${val%"${val##*[![:space:]]}"}"
    fi

    case "$key" in
      NOTARY_KEYCHAIN_PROFILE)
        ENV_NOTARY_KEYCHAIN_PROFILE="$val"
        ;;
      APPLE_API_KEY_PATH)
        if [[ "$val" == "~/"* ]]; then
          val="${HOME%/}/${val#"~/"}"
        fi
        ENV_APPLE_API_KEY_PATH="$val"
        ;;
      APPLE_API_KEY_ID)
        ENV_APPLE_API_KEY_ID="$val"
        ;;
      APPLE_API_ISSUER_ID)
        ENV_APPLE_API_ISSUER_ID="$val"
        ;;
      APPLE_ID)
        ENV_APPLE_ID="$val"
        ;;
      APPLE_APP_SPECIFIC_PASSWORD)
        ENV_APPLE_APP_SPECIFIC_PASSWORD="$val"
        ;;
      APPLE_TEAM_ID)
        ENV_APPLE_TEAM_ID="$val"
        ;;
      DEVELOPMENT_TEAM)
        ENV_DEVELOPMENT_TEAM="$val"
        ;;
      CCX_MANIFEST_SIGNING_KEY)
        if [[ "$SIGN_MANIFEST_KEY_FROM_CLI" -eq 0 && -z "$SIGN_MANIFEST_KEY" ]]; then
          if [[ "$val" == "~/"* ]]; then
            val="${HOME%/}/${val#"~/"}"
          fi
          SIGN_MANIFEST_KEY="$val"
        fi
        ;;
      *)
        ;;
    esac
  done < "$env_file"

  if [[ -z "$ENV_APPLE_TEAM_ID" && -n "$ENV_DEVELOPMENT_TEAM" ]]; then
    ENV_APPLE_TEAM_ID="$ENV_DEVELOPMENT_TEAM"
  fi
}

resolve_notarization_config() {
  if [[ -n "$NOTARIZE_PROFILE" ]]; then
    NOTARIZE_MODE="keychain-profile"
    NOTARIZE_MODE_LABEL="keychain profile"
    NOTARY_KEYCHAIN_PROFILE_RESOLVED="$NOTARIZE_PROFILE"
    return 0
  fi

  if [[ "$NOTARIZE_ENV" -ne 1 ]]; then
    return 0
  fi

  # Mode 1: App Store Connect API Key
  if [[ -n "$ENV_APPLE_API_KEY_PATH" && -n "$ENV_APPLE_API_KEY_ID" && -n "$ENV_APPLE_API_ISSUER_ID" ]]; then
    if [[ -L "$ENV_APPLE_API_KEY_PATH" ]]; then
      echo "error: APPLE_API_KEY_PATH must not be a symlink: $ENV_APPLE_API_KEY_PATH" >&2
      exit 1
    fi
    if [[ ! -f "$ENV_APPLE_API_KEY_PATH" || ! -r "$ENV_APPLE_API_KEY_PATH" ]]; then
      echo "error: APPLE_API_KEY_PATH in $ENV_FILE does not exist, is not a regular file, or is not readable" >&2
      exit 1
    fi
    local key_perms
    key_perms="$(stat -f '%Lp' "$ENV_APPLE_API_KEY_PATH" 2>/dev/null || true)"
    if [[ "$key_perms" != "600" && "$key_perms" != "400" ]]; then
      echo "error: APPLE_API_KEY_PATH ($ENV_APPLE_API_KEY_PATH) permissions (${key_perms:-unknown}) are too permissive; run: chmod 600 \"$ENV_APPLE_API_KEY_PATH\"" >&2
      exit 1
    fi
    NOTARIZE_MODE="api-key"
    NOTARIZE_MODE_LABEL="App Store Connect API Key"
    return 0
  fi

  # Mode 2: Keychain Profile
  if [[ -n "$ENV_NOTARY_KEYCHAIN_PROFILE" ]]; then
    NOTARIZE_MODE="keychain-profile"
    NOTARIZE_MODE_LABEL="keychain profile"
    NOTARY_KEYCHAIN_PROFILE_RESOLVED="$ENV_NOTARY_KEYCHAIN_PROFILE"
    return 0
  fi

  # Mode 3: Apple ID + App-Specific Password (Team ID finalized after signing identity resolution)
  if [[ -n "$ENV_APPLE_ID" && -n "$ENV_APPLE_APP_SPECIFIC_PASSWORD" ]]; then
    echo "warning: Apple ID notarization passes --password on the command line, which may be briefly visible to other local users via ps; prefer App Store Connect API Key (Mode 1) or a Keychain Profile (NOTARY_KEYCHAIN_PROFILE)." >&2
    NOTARIZE_MODE="apple-id"
    NOTARIZE_MODE_LABEL="Apple ID + app-specific password"
    return 0
  fi

  echo "error: incomplete or missing notarization credentials in $ENV_FILE." >&2
  if [[ -n "$ENV_APPLE_API_KEY_PATH" || -n "$ENV_APPLE_API_KEY_ID" || -n "$ENV_APPLE_API_ISSUER_ID" ]]; then
    local missing_api=""
    if [[ -z "$ENV_APPLE_API_KEY_PATH" ]]; then
      missing_api="${missing_api} APPLE_API_KEY_PATH"
    fi
    if [[ -z "$ENV_APPLE_API_KEY_ID" ]]; then
      missing_api="${missing_api} APPLE_API_KEY_ID"
    fi
    if [[ -z "$ENV_APPLE_API_ISSUER_ID" ]]; then
      missing_api="${missing_api} APPLE_API_ISSUER_ID"
    fi
    echo "       App Store Connect API Key mode is missing:${missing_api}" >&2
  fi
  if [[ -n "$ENV_APPLE_ID" || -n "$ENV_APPLE_APP_SPECIFIC_PASSWORD" ]]; then
    local missing_apple=""
    if [[ -z "$ENV_APPLE_ID" ]]; then
      missing_apple="${missing_apple} APPLE_ID"
    fi
    if [[ -z "$ENV_APPLE_APP_SPECIFIC_PASSWORD" ]]; then
      missing_apple="${missing_apple} APPLE_APP_SPECIFIC_PASSWORD"
    fi
    echo "       Apple ID mode is missing:${missing_apple}" >&2
  fi
  echo "       Provide one complete credential set in $ENV_FILE:" >&2
  echo "         1. App Store Connect API Key: APPLE_API_KEY_PATH, APPLE_API_KEY_ID, APPLE_API_ISSUER_ID" >&2
  echo "         2. Keychain Profile:          NOTARY_KEYCHAIN_PROFILE" >&2
  echo "         3. Apple ID:                  APPLE_ID, APPLE_APP_SPECIFIC_PASSWORD (optional: APPLE_TEAM_ID)" >&2
  exit 1
}

if [[ "$NOTARIZE_ENV" -eq 1 ]]; then
  if [[ -n "$ENV_FILE_OVERRIDE" ]]; then
    if [[ "$ENV_FILE_OVERRIDE" == "~/"* ]]; then
      ENV_FILE="${HOME%/}/${ENV_FILE_OVERRIDE#"~/"}"
    elif [[ "$ENV_FILE_OVERRIDE" != /* ]]; then
      ENV_FILE="${ORIG_PWD}/${ENV_FILE_OVERRIDE}"
    else
      ENV_FILE="$ENV_FILE_OVERRIDE"
    fi
  else
    ENV_FILE="${ROOT_DIR}/.env"
  fi
  load_notarize_env "$ENV_FILE"
fi
resolve_notarization_config

validate_manifest_signing_key() {
  local key_path="$1"
  local key_perms

  if [[ "$key_path" == "~/"* ]]; then
    key_path="${HOME%/}/${key_path#"~/"}"
  elif [[ "$key_path" != /* ]]; then
    key_path="${ORIG_PWD}/${key_path}"
  fi

  if [[ -L "$key_path" ]]; then
    echo "error: manifest signing key must not be a symlink: $key_path" >&2
    exit 1
  fi
  if [[ ! -f "$key_path" || ! -r "$key_path" ]]; then
    echo "error: manifest signing key does not exist, is not a regular file, or is not readable: $key_path" >&2
    exit 1
  fi
  key_perms="$(stat -f '%Lp' "$key_path" 2>/dev/null || true)"
  if [[ "$key_perms" != "600" && "$key_perms" != "400" ]]; then
    echo "error: manifest signing key ($key_path) permissions (${key_perms:-unknown}) are too permissive; run: chmod 600 \"$key_path\"" >&2
    exit 1
  fi
  SIGN_MANIFEST_KEY="$key_path"
}

if [[ -n "$SIGN_MANIFEST_KEY" ]]; then
  validate_manifest_signing_key "$SIGN_MANIFEST_KEY"
fi

verify_manifest_key_against_plist() {
  local key_path="$1"
  local plist_path="$2"
  local embedded_key=""

  if [[ ! -f "$plist_path" ]]; then
    echo "error: Info.plist not found for manifest key verification: $plist_path" >&2
    exit 1
  fi

  embedded_key="$(plutil -extract CCXManifestSigningPublicKey raw -o - "$plist_path" 2>/dev/null || true)"
  if [[ -z "$embedded_key" ]]; then
    return 0
  fi

  swift - "$key_path" "$embedded_key" <<'SWIFT_VERIFY_KEY_EOF'
import CryptoKit
import Darwin
import Foundation

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("error: \(message)\n".utf8))
    exit(1)
}

guard CommandLine.arguments.count == 3 else {
    fail("usage: verify-key <key-path> <embedded-public-key>")
}
let keyPath = CommandLine.arguments[1]
let embeddedRaw = CommandLine.arguments[2].trimmingCharacters(in: .whitespacesAndNewlines)
if embeddedRaw.isEmpty {
    exit(0)
}
let upper = embeddedRaw.uppercased()
if upper.contains("REPLACE_ME")
    || upper.contains("PLACEHOLDER")
    || upper.contains("TODO")
    || upper.contains("CHANGEME")
    || embeddedRaw.hasPrefix("$(")
    || (embeddedRaw.hasPrefix("<") && embeddedRaw.hasSuffix(">"))
{
    exit(0)
}

guard let embeddedBytes = Data(base64Encoded: embeddedRaw),
      embeddedBytes.count == 32,
      let embeddedPublicKey = try? Curve25519.Signing.PublicKey(rawRepresentation: embeddedBytes)
else {
    fail("CCXManifestSigningPublicKey in Info.plist is not a valid base64 32-byte Ed25519 public key")
}

let keyFD = Darwin.open(keyPath, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
guard keyFD >= 0 else { fail("unable to open manifest signing key without following symlinks") }
defer { _ = Darwin.close(keyFD) }
var keyStat = stat()
guard Darwin.fstat(keyFD, &keyStat) == 0,
      (keyStat.st_mode & S_IFMT) == S_IFREG,
      (keyStat.st_mode & 0o077) == 0,
      keyStat.st_size > 0,
      keyStat.st_size <= 8192
else {
    fail("manifest signing key must be a regular 0600/0400 file")
}

let keyHandle = FileHandle(fileDescriptor: keyFD, closeOnDealloc: false)
let keyData = (try? keyHandle.readToEnd()) ?? Data()

func parseEd25519PrivateKey(_ raw: Data) throws -> Curve25519.Signing.PrivateKey {
    if raw.count == 32 {
        return try Curve25519.Signing.PrivateKey(rawRepresentation: raw)
    }
    if let text = String(data: raw, encoding: .utf8) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let pemBeginHeader = "-----BEGIN " + "PRIVATE KEY-----"
        if trimmed.contains(pemBeginHeader) {
            let body = trimmed
                .split(whereSeparator: \.isNewline)
                .filter { !$0.hasPrefix("-----") }
                .joined()
            if let der = Data(base64Encoded: body),
               der.count == 48,
               der.prefix(16) == Data([0x30, 0x2e, 0x02, 0x01, 0x00, 0x30, 0x05, 0x06, 0x03, 0x2b, 0x65, 0x70, 0x04, 0x22, 0x04, 0x20])
            {
                return try Curve25519.Signing.PrivateKey(rawRepresentation: der.suffix(32))
            }
        } else if let decoded = Data(base64Encoded: trimmed), decoded.count == 32 {
            return try Curve25519.Signing.PrivateKey(rawRepresentation: decoded)
        }
    }
    fail("unsupported Ed25519 private key format (expected 32-byte raw, base64 32-byte raw, or PKCS#8 PEM)")
}

guard let privateKey = try? parseEd25519PrivateKey(keyData) else {
    fail("invalid Ed25519 private key")
}
guard privateKey.publicKey.rawRepresentation == embeddedPublicKey.rawRepresentation else {
    fail("manifest signing key public key does not match CCXManifestSigningPublicKey embedded in Info.plist")
}
SWIFT_VERIFY_KEY_EOF
}

sign_checksums_manifest() {
  local key_path="$1"
  local sums_path="$2"
  local sig_path="$3"
  local tmp_sig

  if [[ -L "$sig_path" ]]; then
    echo "error: refusing to overwrite symlinked signature file: $sig_path" >&2
    exit 1
  fi
  tmp_sig="$(mktemp "${OUT_DIR_ABS}/.SHA256SUMS.txt.sig.tmp.XXXXXX")"
  CLEANUP_PATHS+=("$tmp_sig")

  swift - "$key_path" "$sums_path" "$tmp_sig" <<'SWIFT_SIGN_EOF'
import CryptoKit
import Darwin
import Foundation

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("error: \(message)\n".utf8))
    exit(1)
}

guard CommandLine.arguments.count == 4 else {
    fail("usage: sign <key-path> <sums-path> <out-sig-path>")
}
let keyPath = CommandLine.arguments[1]
let sumsPath = CommandLine.arguments[2]
let outSigPath = CommandLine.arguments[3]

let keyFD = Darwin.open(keyPath, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
guard keyFD >= 0 else { fail("unable to open manifest signing key without following symlinks") }
defer { _ = Darwin.close(keyFD) }
var keyStat = stat()
guard Darwin.fstat(keyFD, &keyStat) == 0,
      (keyStat.st_mode & S_IFMT) == S_IFREG,
      (keyStat.st_mode & 0o077) == 0,
      keyStat.st_size > 0,
      keyStat.st_size <= 8192
else {
    fail("manifest signing key must be a regular 0600/0400 file")
}

let keyHandle = FileHandle(fileDescriptor: keyFD, closeOnDealloc: false)
let keyData = (try? keyHandle.readToEnd()) ?? Data()

func parseEd25519PrivateKey(_ raw: Data) throws -> Curve25519.Signing.PrivateKey {
    if raw.count == 32 {
        return try Curve25519.Signing.PrivateKey(rawRepresentation: raw)
    }
    if let text = String(data: raw, encoding: .utf8) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let pemBeginHeader = "-----BEGIN " + "PRIVATE KEY-----"
        if trimmed.contains(pemBeginHeader) {
            let body = trimmed
                .split(whereSeparator: \.isNewline)
                .filter { !$0.hasPrefix("-----") }
                .joined()
            if let der = Data(base64Encoded: body),
               der.count == 48,
               der.prefix(16) == Data([0x30, 0x2e, 0x02, 0x01, 0x00, 0x30, 0x05, 0x06, 0x03, 0x2b, 0x65, 0x70, 0x04, 0x22, 0x04, 0x20])
            {
                return try Curve25519.Signing.PrivateKey(rawRepresentation: der.suffix(32))
            }
        } else if let decoded = Data(base64Encoded: trimmed), decoded.count == 32 {
            return try Curve25519.Signing.PrivateKey(rawRepresentation: decoded)
        }
    }
    fail("unsupported Ed25519 private key format (expected 32-byte raw, base64 32-byte raw, or PKCS#8 PEM)")
}

guard let privateKey = try? parseEd25519PrivateKey(keyData) else {
    fail("invalid Ed25519 private key")
}
guard let manifestData = try? Data(contentsOf: URL(fileURLWithPath: sumsPath)), !manifestData.isEmpty else {
    fail("unable to read SHA256SUMS.txt for signing")
}
guard let signature = try? privateKey.signature(for: manifestData),
      privateKey.publicKey.isValidSignature(signature, for: manifestData)
else {
    fail("failed to generate and verify Ed25519 manifest signature")
}
let encoded = signature.base64EncodedString() + "\n"
do {
    try Data(encoded.utf8).write(to: URL(fileURLWithPath: outSigPath), options: .atomic)
} catch {
    fail("failed to write SHA256SUMS.txt.sig")
}
SWIFT_SIGN_EOF

  chmod 644 "$tmp_sig"
  mv -- "$tmp_sig" "$sig_path"
}

export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"

if ! command -v xcodegen >/dev/null 2>&1; then
  echo "error: xcodegen not found. Install it with: brew install xcodegen" >&2
  exit 1
fi

VERSION="$(awk -F: '/^[[:space:]]*MARKETING_VERSION:/ { gsub(/["'\''[:space:]]/, "", $2); print $2; exit }' project.yml)"
BUILD_NUMBER="$(awk -F: '/^[[:space:]]*CURRENT_PROJECT_VERSION:/ { gsub(/["'\''[:space:]]/, "", $2); print $2; exit }' project.yml)"
if [[ ! "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  echo "error: invalid MARKETING_VERSION in project.yml: '$VERSION'" >&2
  exit 1
fi
if [[ ! "$BUILD_NUMBER" =~ ^[0-9]+$ ]]; then
  echo "error: invalid CURRENT_PROJECT_VERSION in project.yml: '$BUILD_NUMBER'" >&2
  exit 1
fi

CLEANUP_PATHS=()
cleanup() {
  local p
  for p in ${CLEANUP_PATHS[@]+"${CLEANUP_PATHS[@]}"}; do
    if [[ -n "$p" && ( -e "$p" || -L "$p" ) ]]; then
      rm -rf -- "$p"
    fi
  done
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# Resolves a valid, unexpired codesigning identity matching $1 (exact SHA-1 hash or anchored
# certificate name prefix). Sets global RESOLVED_SIGN_HASH, RESOLVED_SIGN_NAME, and RESOLVED_TEAM_ID.
RESOLVED_SIGN_HASH=""
RESOLVED_SIGN_NAME=""
RESOLVED_TEAM_ID=""

resolve_codesign_identity() {
  local query="$1"
  local identities_file pem_file line hash name cert idx cert_hash subject team

  identities_file="$(mktemp "${TMPDIR:-/tmp}/ccx-identities.XXXXXX")"
  CLEANUP_PATHS+=("$identities_file")
  security find-identity -v -p codesigning 2>/dev/null > "$identities_file" || true

  pem_file="$(mktemp "${TMPDIR:-/tmp}/ccx-certs.XXXXXX")"
  CLEANUP_PATHS+=("$pem_file")

  local query_upper hash_upper
  query_upper="$(printf '%s' "$query" | tr '[:lower:]' '[:upper:]')"

  while IFS= read -r line; do
    # Lines look like:  1) ABCDEF0123... "Developer ID Application: Name (TEAMID)"
    hash="$(printf '%s\n' "$line" | sed -nE 's/^[[:space:]]*[0-9]+\)[[:space:]]+([A-Fa-f0-9]{40})[[:space:]]+"(.*)"$/\1/p')"
    name="$(printf '%s\n' "$line" | sed -nE 's/^[[:space:]]*[0-9]+\)[[:space:]]+([A-Fa-f0-9]{40})[[:space:]]+"(.*)"$/\2/p')"
    [[ -n "$hash" && -n "$name" ]] || continue

    hash_upper="$(printf '%s' "$hash" | tr '[:lower:]' '[:upper:]')"
    if [[ "$hash_upper" != "$query_upper" && "$name" != "$query"* ]]; then
      continue
    fi

    : > "$pem_file"
    security find-certificate -c "$name" -a -p > "$pem_file" 2>/dev/null || continue

    idx=0
    while true; do
      cert="$(awk -v target="$idx" '
        /-----BEGIN CERTIFICATE-----/ { in_cert = 1; buf = $0 "\n"; next }
        in_cert { buf = buf $0 "\n" }
        /-----END CERTIFICATE-----/ {
          if (count == target) { printf "%s", buf; exit }
          count++; in_cert = 0; buf = ""
        }
      ' "$pem_file")"
      [[ -n "$cert" ]] || break
      idx=$((idx + 1))

      if ! printf '%s' "$cert" | openssl x509 -noout -checkend 0 >/dev/null 2>&1; then
        continue
      fi
      cert_hash="$(printf '%s' "$cert" | openssl x509 -noout -fingerprint -sha1 2>/dev/null \
        | sed -E 's/^.*=//; s/://g' | tr '[:lower:]' '[:upper:]' || true)"
      if [[ "$cert_hash" != "$(printf '%s' "$hash" | tr '[:lower:]' '[:upper:]')" ]]; then
        continue
      fi

      subject="$(printf '%s' "$cert" | openssl x509 -noout -subject 2>/dev/null || true)"
      team="$(printf '%s\n' "$subject" | grep -Eo 'OU[[:space:]]*=[[:space:]]*[A-Z0-9]{10}' | head -n 1 | grep -Eo '[A-Z0-9]{10}$' || true)"
      if [[ -n "$team" ]]; then
        RESOLVED_SIGN_HASH="$cert_hash"
        RESOLVED_SIGN_NAME="$name"
        RESOLVED_TEAM_ID="$team"
        return 0
      fi
    done
  done < "$identities_file"

  return 1
}

SIGN_IDENTITY=""
TEAM_ID="${DEVELOPMENT_TEAM:-}"
SIGN_ARGS=()

if [[ "$ADHOC" -eq 1 ]]; then
  echo "warning: using ad-hoc signing (--adhoc); output is for local testing only and will NOT pass Gatekeeper." >&2
  SIGN_IDENTITY="-"
  SIGN_ARGS+=(
    "CODE_SIGN_STYLE=Manual"
    "CODE_SIGN_IDENTITY=-"
    "DEVELOPMENT_TEAM="
    "ENABLE_HARDENED_RUNTIME=NO"
    "OTHER_CODE_SIGN_FLAGS="
  )
else
  IDENTITY_QUERY="${SIGN_IDENTITY_OVERRIDE:-Developer ID Application:}"
  if resolve_codesign_identity "$IDENTITY_QUERY"; then
    SIGN_IDENTITY="$RESOLVED_SIGN_HASH"
    if [[ -z "$TEAM_ID" ]]; then
      TEAM_ID="$RESOLVED_TEAM_ID"
    fi
    echo "==> Signing with \"$RESOLVED_SIGN_NAME\" (Team ID $TEAM_ID)"
  else
    if [[ -n "$SIGN_IDENTITY_OVERRIDE" ]]; then
      echo "error: signing identity '$SIGN_IDENTITY_OVERRIDE' not found or expired in Keychain." >&2
    else
      echo "error: no valid, unexpired \"Developer ID Application\" identity found in Keychain." >&2
      echo "       Install a Developer ID Application certificate, pass --sign-identity \"<id>\", or pass --adhoc for local packaging." >&2
    fi
    exit 1
  fi

  SIGN_ARGS+=(
    "CODE_SIGN_STYLE=Manual"
    "CODE_SIGN_IDENTITY=$SIGN_IDENTITY"
    "DEVELOPMENT_TEAM=$TEAM_ID"
    "ENABLE_HARDENED_RUNTIME=YES"
    "CODE_SIGN_INJECT_BASE_ENTITLEMENTS=NO"
    "OTHER_CODE_SIGN_FLAGS=--timestamp"
  )
fi

if [[ "$NOTARIZE_MODE" == "apple-id" ]]; then
  NOTARY_TEAM_ID_RESOLVED="${ENV_APPLE_TEAM_ID:-$TEAM_ID}"
  if [[ -z "$NOTARY_TEAM_ID_RESOLVED" ]]; then
    echo "error: Apple ID notarization requires APPLE_TEAM_ID in $ENV_FILE (or a resolved signing Team ID)" >&2
    exit 1
  fi
fi

if [[ -n "$NOTARIZE_MODE" ]]; then
  echo "==> Notarization enabled (${NOTARIZE_MODE_LABEL})"
fi

parse_json_field() {
  local json_input="$1"
  local key="$2"
  local val=""
  if val="$(printf '%s' "$json_input" | plutil -extract "$key" raw -o - - 2>/dev/null)"; then
    printf '%s' "$val"
  fi
}

notarize_artifact() {
  local artifact="$1"
  local artifact_name submit_target notary_stage
  local submit_json="" submit_rc=0
  local submission_id="" submission_status="" submission_message=""
  local NOTARY_ARGS=()

  artifact_name="$(basename "$artifact")"
  submit_target="$artifact"

  case "$NOTARIZE_MODE" in
    api-key)
      NOTARY_ARGS=(
        --key "$ENV_APPLE_API_KEY_PATH"
        --key-id "$ENV_APPLE_API_KEY_ID"
        --issuer "$ENV_APPLE_API_ISSUER_ID"
      )
      ;;
    keychain-profile)
      NOTARY_ARGS=(
        --keychain-profile "$NOTARY_KEYCHAIN_PROFILE_RESOLVED"
      )
      ;;
    apple-id)
      NOTARY_ARGS=(
        --apple-id "$ENV_APPLE_ID"
        --team-id "$NOTARY_TEAM_ID_RESOLVED"
        --password "$ENV_APPLE_APP_SPECIFIC_PASSWORD"
      )
      ;;
    *)
      echo "error: unsupported notarization mode '${NOTARIZE_MODE}'" >&2
      exit 1
      ;;
  esac

  echo "==> Submitting ${artifact_name} for notarization (${NOTARIZE_MODE_LABEL})"

  if [[ -d "$artifact" ]]; then
    notary_stage="$(mktemp -d "${TMPDIR:-/tmp}/ccx-notary.XXXXXX")"
    CLEANUP_PATHS+=("$notary_stage")
    submit_target="${notary_stage}/${artifact_name%.app}.zip"
    ditto -c -k --keepParent -- "$artifact" "$submit_target"
  fi

  submit_json="$(xcrun notarytool submit "$submit_target" "${NOTARY_ARGS[@]}" --wait --output-format json)" || submit_rc=$?

  if [[ -n "$submit_json" ]]; then
    submission_id="$(parse_json_field "$submit_json" "id")"
    submission_status="$(parse_json_field "$submit_json" "status")"
    submission_message="$(parse_json_field "$submit_json" "message")"
  fi

  if [[ -n "$submission_id" || -n "$submission_status" ]]; then
    echo "    [info] Notary submission ID: ${submission_id:-<unknown>}, status: ${submission_status:-<unknown>}"
  fi

  if [[ "$submit_rc" -ne 0 || "$submission_status" != "Accepted" ]]; then
    echo "error: notarization failed for ${artifact_name} (status: ${submission_status:-unknown}, exit: ${submit_rc})" >&2
    if [[ -n "$submission_message" ]]; then
      echo "       message: ${submission_message}" >&2
    elif [[ -z "$submission_status" && -n "$submit_json" ]]; then
      printf '%s\n' "$submit_json" >&2
    fi
    if [[ -n "$submission_id" ]]; then
      if [[ "$submission_id" =~ ^[0-9a-fA-F-]+$ ]]; then
        echo "==> Fetching Apple notary log for submission ${submission_id}" >&2
        xcrun notarytool log "$submission_id" "${NOTARY_ARGS[@]}" >&2 || echo "warning: failed to fetch notary log for submission ${submission_id}" >&2
      else
        echo "warning: ignoring malformed notary submission ID" >&2
      fi
    fi
    exit 1
  fi

  xcrun stapler staple "$artifact"
  xcrun stapler validate "$artifact"
  echo "    [ok] ${artifact_name} notarized and stapled"
}

echo "==> Packaging CCX v${VERSION} (${BUILD_NUMBER}) for ${ARCH_MODE}"
echo "==> Generating CCX.xcodeproj"
xcodegen generate --spec project.yml --quiet

DERIVED_DATA_DIR="$(mktemp -d "${TMPDIR:-/tmp}/ccx-release-build.XXXXXX")"
CLEANUP_PATHS+=("$DERIVED_DATA_DIR")

echo "==> Building Release (${XCODE_ARCHS})"
xcodebuild \
  -project CCX.xcodeproj \
  -scheme CCX \
  -configuration Release \
  -destination "$XCODE_DESTINATION" \
  -derivedDataPath "$DERIVED_DATA_DIR" \
  "ARCHS=$XCODE_ARCHS" \
  "ONLY_ACTIVE_ARCH=NO" \
  ${SIGN_ARGS[@]+"${SIGN_ARGS[@]}"} \
  build

BUILT_APP="$DERIVED_DATA_DIR/Build/Products/Release/CCX.app"
APP_BIN="$BUILT_APP/Contents/MacOS/CCX"
INFO_PLIST="$BUILT_APP/Contents/Info.plist"

if [[ ! -d "$BUILT_APP" || ! -x "$APP_BIN" ]]; then
  echo "error: Release build succeeded but $BUILT_APP is missing or incomplete" >&2
  exit 1
fi

echo "==> Verifying built bundle"
./scripts/check-release-binary.sh "$APP_BIN"

# (a) Validate Info.plist syntax.
plutil -lint "$INFO_PLIST" >/dev/null
echo "    [ok] Info.plist valid"

if [[ -n "$SIGN_MANIFEST_KEY" ]]; then
  verify_manifest_key_against_plist "$SIGN_MANIFEST_KEY" "$INFO_PLIST"
  echo "    [ok] Manifest signing key matches CCXManifestSigningPublicKey in Info.plist (if embedded)"
fi

# (b) Verify requested architecture(s).
FILE_INFO="$(file "$APP_BIN")"
LIPO_ARCHS="$(lipo -archs "$APP_BIN")"
echo "    [info] Binary: $FILE_INFO"
case "$ARCH_MODE" in
  universal)
    if [[ " $LIPO_ARCHS " != *" arm64 "* || " $LIPO_ARCHS " != *" x86_64 "* ]]; then
      echo "error: expected universal binary (arm64 + x86_64), got: $LIPO_ARCHS" >&2
      exit 1
    fi
    ;;
  arm64)
    if [[ " $LIPO_ARCHS " != *" arm64 "* ]]; then
      echo "error: expected arm64 binary, got: $LIPO_ARCHS" >&2
      exit 1
    fi
    ;;
  x86_64)
    if [[ " $LIPO_ARCHS " != *" x86_64 "* ]]; then
      echo "error: expected x86_64 binary, got: $LIPO_ARCHS" >&2
      exit 1
    fi
    ;;
esac
echo "    [ok] Architectures verified: $LIPO_ARCHS"

# (c) Verify zero non-Apple / third-party local dylib dependencies across all slices.
BAD_DYLIBS="$(otool -L -arch all "$APP_BIN" \
  | sed -nE 's/^[[:space:]]+(.*)[[:space:]]+\(compatibility version.*$/\1/p' \
  | sort -u \
  | while IFS= read -r lib; do
      case "$lib" in
        /System/Library/* | /usr/lib/* | @rpath/* | @executable_path/* | @loader_path/*)
          ;;
        *)
          printf '%s\n' "$lib"
          ;;
      esac
    done)"
if [[ -n "$BAD_DYLIBS" ]]; then
  echo "error: found non-Apple dynamic library dependencies in $APP_BIN:" >&2
  printf '%s\n' "$BAD_DYLIBS" >&2
  exit 1
fi
echo "    [ok] No non-Apple dylib dependencies"

# (d) Verify code signature strictly.
codesign --verify --deep --strict --verbose=2 "$BUILT_APP"
echo "    [ok] codesign --verify --deep --strict passed"

# (e) Verify entitlements and Hardened Runtime flag.
ENTITLEMENTS_XML="$(codesign -d --entitlements - --xml "$BUILT_APP" 2>/dev/null || true)"
if [[ -z "$ENTITLEMENTS_XML" ]]; then
  echo "error: failed to read XML entitlements from $BUILT_APP" >&2
  exit 1
fi

extract_entitlement_bool() {
  local key="$1"
  local escaped_key="${key//./\\.}"
  printf '%s' "$ENTITLEMENTS_XML" | plutil -extract "$escaped_key" raw -o - - 2>/dev/null || true
}

AUDIO_INPUT_ENT="$(extract_entitlement_bool "com.apple.security.device.audio-input")"
if [[ "$AUDIO_INPUT_ENT" != "true" ]]; then
  echo "error: com.apple.security.device.audio-input entitlement must be true in $BUILT_APP (got '${AUDIO_INPUT_ENT:-<missing>}')" >&2
  exit 1
fi
echo "    [ok] com.apple.security.device.audio-input entitlement verified (true)"

APP_SANDBOX_ENT="$(extract_entitlement_bool "com.apple.security.app-sandbox")"
if [[ -n "$APP_SANDBOX_ENT" && "$APP_SANDBOX_ENT" != "false" ]]; then
  echo "error: com.apple.security.app-sandbox must be false or omitted in $BUILT_APP (got '$APP_SANDBOX_ENT')" >&2
  exit 1
fi
echo "    [ok] Non-sandboxed entitlement verified"

if [[ "$ADHOC" -eq 0 ]]; then
  FORBIDDEN_ENTITLEMENTS=(
    "com.apple.security.get-task-allow"
    "com.apple.security.cs.disable-library-validation"
    "com.apple.security.cs.allow-jit"
    "com.apple.security.cs.allow-unsigned-executable-memory"
    "com.apple.security.cs.debugger"
    "com.apple.security.cs.allow-dyld-environment-variables"
  )
  for forbidden_ent in "${FORBIDDEN_ENTITLEMENTS[@]}"; do
    ent_val="$(extract_entitlement_bool "$forbidden_ent")"
    if [[ "$ent_val" == "true" ]]; then
      echo "error: forbidden entitlement $forbidden_ent=true present in $BUILT_APP" >&2
      printf '%s\n' "$ENTITLEMENTS_XML" >&2
      exit 1
    fi
  done
  echo "    [ok] No debug or Hardened Runtime escape entitlements present"

  CODESIGN_INFO="$(codesign -dvv "$BUILT_APP" 2>&1)"
  if ! printf '%s\n' "$CODESIGN_INFO" | grep -Eq 'flags=.*runtime'; then
    echo "error: Hardened Runtime flag not present in code signature" >&2
    printf '%s\n' "$CODESIGN_INFO" >&2
    exit 1
  fi
  if ! printf '%s\n' "$CODESIGN_INFO" | grep -q 'Timestamp='; then
    echo "error: secure timestamp missing from code signature" >&2
    printf '%s\n' "$CODESIGN_INFO" >&2
    exit 1
  fi
  echo "    [ok] Hardened Runtime & secure timestamp verified"
fi

# Resolve output directory path and copy verified CCX.app cleanly.
LSREGISTER="/System/Library/Frameworks/CoreServices.framework/Versions/Current/Frameworks/LaunchServices.framework/Versions/Current/Support/lsregister"
if [[ -x "$LSREGISTER" ]]; then
  "$LSREGISTER" -u "$BUILT_APP" >/dev/null 2>&1 || true
fi

if [[ -L "$OUT_DIR" ]]; then
  echo "error: output directory must not be a symlink: $OUT_DIR" >&2
  exit 1
fi
mkdir -p -- "$OUT_DIR"
OUT_DIR_ABS="$(cd -- "$OUT_DIR" && pwd)"
DIST_APP="$OUT_DIR_ABS/CCX.app"
if [[ -L "$DIST_APP" ]]; then
  echo "error: refusing to overwrite symlinked app bundle: $DIST_APP" >&2
  exit 1
fi

APP_STAGE_DIR="$(mktemp -d "${OUT_DIR_ABS}/.CCX.app.stage.XXXXXX")"
CLEANUP_PATHS+=("$APP_STAGE_DIR")
ditto -- "$BUILT_APP" "$APP_STAGE_DIR/CCX.app"
rm -rf -- "$DIST_APP"
mv -- "$APP_STAGE_DIR/CCX.app" "$DIST_APP"
if [[ -x "$LSREGISTER" ]]; then
  "$LSREGISTER" -u "$DIST_APP" >/dev/null 2>&1 || true
fi

if [[ -n "$NOTARIZE_MODE" ]]; then
  notarize_artifact "$DIST_APP"
  codesign --verify --deep --strict --verbose=2 "$DIST_APP"
  echo "    [ok] Post-staple codesign --verify --deep --strict passed"
fi

ARTIFACT_BASENAMES=()
DMG_PATH=""

if [[ "$BUILD_ZIP" -eq 1 ]]; then
  ZIP_NAME="CCX-${VERSION}-macOS-${ARCH_MODE}.zip"
  ZIP_PATH="$OUT_DIR_ABS/$ZIP_NAME"
  if [[ -L "$ZIP_PATH" ]]; then
    echo "error: refusing to overwrite symlinked archive: $ZIP_PATH" >&2
    exit 1
  fi
  rm -f -- "$ZIP_PATH"
  echo "==> Creating $ZIP_NAME"
  ditto -c -k --keepParent --norsrc --noextattr -- "$DIST_APP" "$ZIP_PATH"
  ARTIFACT_BASENAMES+=("$ZIP_NAME")
fi

if [[ "$BUILD_DMG" -eq 1 ]]; then
  DMG_NAME="CCX-${VERSION}-macOS-${ARCH_MODE}.dmg"
  DMG_PATH="$OUT_DIR_ABS/$DMG_NAME"
  if [[ -L "$DMG_PATH" ]]; then
    echo "error: refusing to overwrite symlinked disk image: $DMG_PATH" >&2
    exit 1
  fi
  DMG_STAGE="$(mktemp -d "${TMPDIR:-/tmp}/ccx-dmg-stage.XXXXXX")"
  CLEANUP_PATHS+=("$DMG_STAGE")

  ditto -- "$DIST_APP" "$DMG_STAGE/CCX.app"
  ln -s /Applications "$DMG_STAGE/Applications"

  rm -f -- "$DMG_PATH"
  echo "==> Creating $DMG_NAME"
  hdiutil create \
    -volname "CCX ${VERSION}" \
    -srcfolder "$DMG_STAGE" \
    -ov \
    -format UDZO \
    -imagekey zlib-level=9 \
    "$DMG_PATH" >/dev/null

  if [[ "$ADHOC" -eq 0 ]]; then
    codesign --force --sign "$SIGN_IDENTITY" --timestamp "$DMG_PATH"
  fi

  if [[ -n "$NOTARIZE_MODE" ]]; then
    notarize_artifact "$DMG_PATH"
  fi
  ARTIFACT_BASENAMES+=("$DMG_NAME")
fi

if [[ "${#ARTIFACT_BASENAMES[@]}" -gt 0 ]]; then
  echo "==> Generating SHA256SUMS.txt"
  TMP_SUMS="$(mktemp "${OUT_DIR_ABS}/.SHA256SUMS.txt.tmp.XXXXXX")"
  CLEANUP_PATHS+=("$TMP_SUMS")
  (
    cd -- "$OUT_DIR_ABS"
    shasum -a 256 ${ARTIFACT_BASENAMES[@]+"${ARTIFACT_BASENAMES[@]}"} > "$TMP_SUMS"
  )
  chmod 644 "$TMP_SUMS"
  if [[ -L "$OUT_DIR_ABS/SHA256SUMS.txt" ]]; then
    echo "error: refusing to overwrite symlinked SHA256SUMS.txt" >&2
    exit 1
  fi
  mv -- "$TMP_SUMS" "$OUT_DIR_ABS/SHA256SUMS.txt"

  if [[ -n "$SIGN_MANIFEST_KEY" ]]; then
    echo "==> Signing SHA256SUMS.txt -> SHA256SUMS.txt.sig (Ed25519)"
    sign_checksums_manifest "$SIGN_MANIFEST_KEY" "$OUT_DIR_ABS/SHA256SUMS.txt" "$OUT_DIR_ABS/SHA256SUMS.txt.sig"
    echo "    [ok] SHA256SUMS.txt.sig generated and self-verified"
  fi
fi

echo "==> Gatekeeper assessment (spctl)"
if [[ -n "$NOTARIZE_MODE" ]]; then
  spctl -a -t exec -vv "$DIST_APP"
  if [[ "$BUILD_DMG" -eq 1 && -f "$DMG_PATH" ]]; then
    spctl -a -t open --context context:primary-signature -vv "$DMG_PATH"
  fi
  # Derived data is temporary. Keep matching debug symbols out of the public artifacts.
  if [[ -L .build ]]; then
    echo "error: refusing to retain debug symbols through a symlink" >&2
    exit 1
  fi
  mkdir -p .build
  SYMBOL_DIR="$(mktemp -d ".build/CCX-${VERSION}-${BUILD_NUMBER}-${ARCH_MODE}.symbols.XXXXXX")"
  ditto -- "${BUILT_APP}.dSYM" "$SYMBOL_DIR/CCX.app.dSYM"
  echo "    [ok] Local debug symbols saved in $SYMBOL_DIR"
else
  spctl -a -t exec -vv "$DIST_APP" 2>&1 || true
fi

echo ""
echo "==> Release artifacts ready in $OUT_DIR_ABS:"
ls -lh "$OUT_DIR_ABS"
if [[ -f "$OUT_DIR_ABS/SHA256SUMS.txt" ]]; then
  echo ""
  cat "$OUT_DIR_ABS/SHA256SUMS.txt"
fi

if [[ "$ADHOC" -eq 0 && -z "$NOTARIZE_MODE" ]]; then
  echo ""
  echo "Note: Bundle is Developer ID signed with Hardened Runtime, but NOT YET NOTARIZED."
  echo "To notarize and staple for zero-warning Gatekeeper installs on external Macs:"
  echo "  Option A (gitignored .env with App Store Connect API key, keychain profile, or Apple ID):"
  echo "     chmod 600 .env"
  echo "     ./scripts/package-release.sh --arch ${ARCH_MODE} --notarize-env"
  echo "  Option B (notarytool keychain profile):"
  echo "     xcrun notarytool store-credentials \"CCX-Notary\" --apple-id \"<apple-id>\" --team-id \"$TEAM_ID\" --password \"<app-specific-password>\""
  echo "     ./scripts/package-release.sh --arch ${ARCH_MODE} --notarize \"CCX-Notary\""
fi
