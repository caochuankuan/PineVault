/*
 * PineVault WebAuthn plugin — RFC 8949 CBOR subset codec implementation.
 * See cbor.h for references and defensive limits.
 */
#include "cbor.h"

#include <cstring>

namespace pvwebauthn {
namespace cbor {
namespace {

// ---- Decoder ----------------------------------------------------------------

struct Decoder {
    const uint8_t* p;
    size_t n;
    size_t pos = 0;
    uint8_t lastInfo = 0;
    std::string error;

    bool readByte(uint8_t& v) {
        if (pos >= n) { error = "truncated input"; return false; }
        v = p[pos++];
        return true;
    }

    bool readHead(uint8_t& major, uint64_t& argument) {
        uint8_t b;
        if (!readByte(b)) return false;
        major = static_cast<uint8_t>(b >> 5);
        const uint8_t info = static_cast<uint8_t>(b & 0x1F);
        lastInfo = info;
        if (info < 24) {
            argument = info;
            return true;
        }
        if (info == 24) {
            uint8_t v;
            if (!readByte(v)) return false;
            argument = v;
            return true;
        }
        if (info == 25) {
            uint8_t hi, lo;
            if (!readByte(hi) || !readByte(lo)) return false;
            argument = (static_cast<uint64_t>(hi) << 8) | lo;
            return true;
        }
        if (info == 26) {
            uint8_t b0, b1, b2, b3;
            if (!readByte(b0) || !readByte(b1) || !readByte(b2) || !readByte(b3))
                return false;
            argument = (static_cast<uint64_t>(b0) << 24) |
                       (static_cast<uint64_t>(b1) << 16) |
                       (static_cast<uint64_t>(b2) << 8) | b3;
            return true;
        }
        if (info == 27) {
            uint8_t b[8];
            for (int i = 0; i < 8; ++i) {
                if (!readByte(b[i])) return false;
            }
            argument = 0;
            for (int i = 0; i < 8; ++i) {
                argument = (argument << 8) | b[i];
            }
            return true;
        }
        // Info 28/29/30 are reserved; 31 is indefinite-length.
        error = "reserved or indefinite-length additional information";
        return false;
    }

    bool readBytes(size_t len, std::vector<uint8_t>& out) {
        if (pos + len > n) { error = "truncated input"; return false; }
        out.assign(p + pos, p + pos + len);
        pos += len;
        return true;
    }

    bool parse(CborValue& out, int depth) {
        if (depth > static_cast<int>(kMaxDepth)) {
            error = "nesting depth overflow";
            return false;
        }
        uint8_t major;
        uint64_t argument;
        if (!readHead(major, argument)) return false;

        switch (major) {
            case 0:
                out.type = CborType::Uint;
                out.uintValue = argument;
                return true;
            case 1:
                out.type = CborType::Nint;
                out.uintValue = argument;
                return true;
            case 2:
                if (argument > kMaxItemBytes) { error = "byte string too long"; return false; }
                out.type = CborType::Bytes;
                return readBytes(static_cast<size_t>(argument), out.bytes);
            case 3:
                if (argument > kMaxItemBytes) { error = "text string too long"; return false; }
                out.type = CborType::String;
                if (!readBytes(static_cast<size_t>(argument), out.bytes)) return false;
                out.text.assign(reinterpret_cast<const char*>(out.bytes.data()),
                                out.bytes.size());
                return true;
            case 4: {
                if (argument > kMaxArrayElements) { error = "array too large"; return false; }
                out.type = CborType::Array;
                out.array.resize(static_cast<size_t>(argument));
                for (size_t i = 0; i < argument; ++i) {
                    if (!parse(out.array[i], depth + 1)) return false;
                }
                return true;
            }
            case 5: {
                if (argument > kMaxMapEntries) { error = "map too large"; return false; }
                out.type = CborType::Map;
                out.map.resize(static_cast<size_t>(argument));
                for (size_t i = 0; i < argument; ++i) {
                    if (!parse(out.map[i].first, depth + 1)) return false;
                    if (!parse(out.map[i].second, depth + 1)) return false;
                }
                return true;
            }
            case 6:
                out.type = CborType::Tag;
                out.tagNumber = argument;
                out.tagInner = std::unique_ptr<CborValue>(new CborValue());
                return parse(*out.tagInner, depth + 1);
            case 7:
                if (argument == 20) {
                    out.type = CborType::Bool;
                    out.boolValue = false;
                    return true;
                }
                if (argument == 21) {
                    out.type = CborType::Bool;
                    out.boolValue = true;
                    return true;
                }
                if (argument == 22 || argument == 23) {
                    out.type = CborType::Null;
                    return true;
                }
                if (lastInfo == 25 || lastInfo == 26 || lastInfo == 27) {
                    error = "CBOR floats are rejected";
                    return false;
                }
                out.type = CborType::Simple;
                out.uintValue = argument;
                return true;
        }
        return false;  // unreachable
    }
};

}  // namespace

// ---- CborValue accessors -----------------------------------------------------

int64_t CborValue::toInt() const {
    if (type == CborType::Uint) {
        return static_cast<int64_t>(uintValue);
    }
    if (type == CborType::Nint) {
        return -1 - static_cast<int64_t>(uintValue);
    }
    return 0;
}

const CborValue* CborValue::findIntKey(int64_t key) const {
    if (type != CborType::Map) return nullptr;
    for (const auto& kv : map) {
        if (kv.first.type == CborType::Uint &&
            static_cast<int64_t>(kv.first.uintValue) == key) {
            return &kv.second;
        }
        if (kv.first.type == CborType::Nint &&
            -1 - static_cast<int64_t>(kv.first.uintValue) == key) {
            return &kv.second;
        }
    }
    return nullptr;
}

const CborValue* CborValue::findStringKey(const std::string& key) const {
    if (type != CborType::Map) return nullptr;
    for (const auto& kv : map) {
        if (kv.first.type == CborType::String && kv.first.text == key) {
            return &kv.second;
        }
    }
    return nullptr;
}

const CborValue* CborValue::at(size_t index) const {
    if (type != CborType::Array || index >= array.size()) return nullptr;
    return &array[index];
}

size_t CborValue::size() const {
    if (type == CborType::Array) return array.size();
    if (type == CborType::Map) return map.size();
    return 0;
}

// ---- Encoder -----------------------------------------------------------------

void CborWriter::head(uint8_t major, uint64_t argument) {
    const uint8_t m = static_cast<uint8_t>(major << 5);
    if (argument < 24) {
        out_.push_back(static_cast<uint8_t>(m | argument));
        return;
    }
    if (argument <= 0xFF) {
        out_.push_back(static_cast<uint8_t>(m | 24));
        out_.push_back(static_cast<uint8_t>(argument));
        return;
    }
    if (argument <= 0xFFFF) {
        out_.push_back(static_cast<uint8_t>(m | 25));
        out_.push_back(static_cast<uint8_t>((argument >> 8) & 0xFF));
        out_.push_back(static_cast<uint8_t>(argument & 0xFF));
        return;
    }
    if (argument <= 0xFFFFFFFFull) {
        out_.push_back(static_cast<uint8_t>(m | 26));
        out_.push_back(static_cast<uint8_t>((argument >> 24) & 0xFF));
        out_.push_back(static_cast<uint8_t>((argument >> 16) & 0xFF));
        out_.push_back(static_cast<uint8_t>((argument >> 8) & 0xFF));
        out_.push_back(static_cast<uint8_t>(argument & 0xFF));
        return;
    }
    out_.push_back(static_cast<uint8_t>(m | 27));
    for (int i = 7; i >= 0; --i) {
        out_.push_back(static_cast<uint8_t>((argument >> (8 * i)) & 0xFF));
    }
}

void CborWriter::writeUint(uint64_t value) { head(0, value); }

void CborWriter::writeNint(int64_t value) {
    if (value < 0) {
        head(1, static_cast<uint64_t>(-1 - value));
    } else {
        writeUint(static_cast<uint64_t>(value));
    }
}

void CborWriter::writeBool(bool value) { head(7, value ? 21 : 20); }

void CborWriter::writeNull() { head(7, 22); }

void CborWriter::writeSimple(uint8_t simple) { head(7, simple); }

void CborWriter::writeBytes(const uint8_t* data, size_t len) {
    head(2, len);
    if (len > 0) out_.insert(out_.end(), data, data + len);
}

void CborWriter::writeBytes(const std::vector<uint8_t>& data) {
    writeBytes(data.data(), data.size());
}

void CborWriter::writeString(const std::string& text) {
    head(3, text.size());
    out_.insert(out_.end(), text.begin(), text.end());
}

void CborWriter::writeArray(size_t count) { head(4, count); }

void CborWriter::writeMap(size_t count) { head(5, count); }

void CborWriter::writeTag(uint64_t number) { head(6, number); }

void CborWriter::writeValue(const CborValue& value) {
    switch (value.type) {
        case CborType::Invalid:
            break;
        case CborType::Uint:
            writeUint(value.uintValue);
            break;
        case CborType::Nint:
            head(1, value.uintValue);
            break;
        case CborType::Bool:
            writeBool(value.boolValue);
            break;
        case CborType::Null:
            writeNull();
            break;
        case CborType::Simple:
            writeSimple(static_cast<uint8_t>(value.uintValue));
            break;
        case CborType::Bytes:
            writeBytes(value.bytes);
            break;
        case CborType::String:
            writeString(value.text);
            break;
        case CborType::Array:
            writeArray(value.array.size());
            for (const auto& child : value.array) writeValue(child);
            break;
        case CborType::Map:
            writeMap(value.map.size());
            for (const auto& kv : value.map) {
                writeValue(kv.first);
                writeValue(kv.second);
            }
            break;
        case CborType::Tag:
            writeTag(value.tagNumber);
            if (value.tagInner) writeValue(*value.tagInner);
            break;
    }
}

std::vector<uint8_t> encodeCbor(const CborValue& value) {
    CborWriter writer;
    writer.writeValue(value);
    return writer.takeData();
}

// ---- Decoder public entry points ---------------------------------------------

bool decodeCbor(const uint8_t* data, size_t len, CborValue& out,
                std::string* err) {
    if (data == nullptr || len == 0) {
        if (err) *err = "empty CBOR input";
        return false;
    }
    Decoder decoder;
    decoder.p = data;
    decoder.n = len;
    if (!decoder.parse(out, 0)) {
        if (err) *err = decoder.error;
        return false;
    }
    if (decoder.pos != len) {
        if (err) *err = "trailing bytes after document";
        return false;
    }
    return true;
}

bool decodeCbor(const std::vector<uint8_t>& data, CborValue& out,
                std::string* err) {
    return decodeCbor(data.data(), data.size(), out, err);
}

// ---- WebAuthn request parsing ------------------------------------------------

namespace {

bool IsString(const CborValue* v) {
    return v != nullptr && v->type == CborType::String;
}

bool IsBytes(const CborValue* v) {
    return v != nullptr && v->type == CborType::Bytes;
}

}  // namespace

bool parseMakeCredentialRequest(const CborValue& root,
                                MakeCredentialRequest& out, std::string* err) {
    if (root.type != CborType::Map) {
        if (err) *err = "makeCredential root is not a map";
        return false;
    }

    const CborValue* challenge = root.findIntKey(1);
    if (!IsBytes(challenge) || challenge->bytes.size() != 32) {
        if (err) *err = "clientDataHash (key 1) missing or not 32 bytes";
        return false;
    }
    out.clientDataHash = challenge->bytes;

    // CTAP2: rp / user / pubKeyCredParams / descriptor / options are DOM-derived
    // structures encoded via JSON-to-CBOR, so their inner map keys are text
    // strings ("id", "name", ...), whereas the top-level command parameter keys
    // are integers (0x01..0x09). Ref: CTAP 2.1 §6.1 & §11.3 message encoding.
    const CborValue* rp = root.findIntKey(2);
    if (rp == nullptr || rp->type != CborType::Map) {
        if (err) *err = "rp map (key 2) missing";
        return false;
    }
    if (const auto* id = rp->findStringKey("id")) {
        if (IsString(id)) out.rpId = id->text;
    }
    if (const auto* name = rp->findStringKey("name")) {
        if (IsString(name)) out.rpName = name->text;
    }

    const CborValue* user = root.findIntKey(3);
    if (user == nullptr || user->type != CborType::Map) {
        if (err) *err = "user map (key 3) missing";
        return false;
    }
    if (const auto* id = user->findStringKey("id")) {
        if (IsBytes(id)) out.userId = id->bytes;
    }
    if (const auto* name = user->findStringKey("name")) {
        if (IsString(name)) out.userName = name->text;
    }
    if (const auto* display = user->findStringKey("displayName")) {
        if (IsString(display)) out.userDisplayName = display->text;
    }

    const CborValue* params = root.findIntKey(4);
    if (params != nullptr && params->type == CborType::Array) {
        for (const auto& param : params->array) {
            if (param.type != CborType::Map) continue;
            const CborValue* type = param.findStringKey("type");
            const CborValue* alg = param.findStringKey("alg");
            if (type != nullptr && IsString(type) && type->text == "public-key" &&
                alg != nullptr &&
                (alg->type == CborType::Uint || alg->type == CborType::Nint) &&
                alg->toInt() == -7) {
                out.supportsEs256 = true;
            }
        }
    }

    const CborValue* exclude = root.findIntKey(5);
    if (exclude != nullptr && exclude->type == CborType::Array) {
        for (const auto& descriptor : exclude->array) {
            if (descriptor.type != CborType::Map) continue;
            if (const auto* id = descriptor.findStringKey("id")) {
                if (IsBytes(id)) out.excludeCredentials.push_back(id->bytes);
            }
        }
    }

    const CborValue* options = root.findIntKey(7);
    if (options != nullptr && options->type == CborType::Map) {
        if (const auto* uv = options->findStringKey("uv")) {
            if (uv->type == CborType::Bool) {
                out.userVerificationRequired = uv->boolValue;
            }
        }
    }
    const CborValue* pinUvAuthParam = root.findIntKey(8);
    if (pinUvAuthParam != nullptr && IsBytes(pinUvAuthParam) &&
        !pinUvAuthParam->bytes.empty()) {
        out.userVerificationRequired = true;
    }
    return true;
}

bool parseGetAssertionRequest(const CborValue& root, GetAssertionRequest& out,
                              std::string* err) {
    if (root.type != CborType::Map) {
        if (err) *err = "getAssertion root is not a map";
        return false;
    }

    const CborValue* rpId = root.findIntKey(1);
    if (!IsString(rpId)) {
        if (err) *err = "rpId (key 1) missing or not a string";
        return false;
    }
    out.rpId = rpId->text;

    const CborValue* challenge = root.findIntKey(2);
    if (!IsBytes(challenge) || challenge->bytes.size() != 32) {
        if (err) *err = "clientDataHash (key 2) missing or not 32 bytes";
        return false;
    }
    out.clientDataHash = challenge->bytes;

    const CborValue* allow = root.findIntKey(3);
    if (allow != nullptr && allow->type == CborType::Array) {
        for (const auto& descriptor : allow->array) {
            if (descriptor.type != CborType::Map) continue;
            if (const auto* id = descriptor.findStringKey("id")) {
                if (IsBytes(id)) out.allowList.push_back(id->bytes);
            }
        }
    }

    // CTAP2 §6.2: options is (0x05) map with string keys ("up", "uv") and boolean
    // values; pinUvAuthParam is (0x06) bstr.
    const CborValue* options = root.findIntKey(5);
    if (options != nullptr && options->type == CborType::Map) {
        if (const auto* v = options->findStringKey("uv")) {
            if (v->type == CborType::Bool) {
                out.userVerificationRequired = v->boolValue;
            }
        }
    }
    const CborValue* pinUvAuthParam = root.findIntKey(6);
    if (pinUvAuthParam != nullptr && IsBytes(pinUvAuthParam) &&
        !pinUvAuthParam->bytes.empty()) {
        out.userVerificationRequired = true;
    }
    return true;
}

// ---- WebAuthn response encoding ---------------------------------------------

std::vector<uint8_t> encodeCoseEs256PublicKey(const std::vector<uint8_t>& x,
                                             const std::vector<uint8_t>& y) {
    std::vector<uint8_t> empty;
    if (x.size() != 32 || y.size() != 32) return empty;

    CborWriter writer;
    writer.writeMap(5);
    writer.writeUint(1);
    writer.writeUint(2);  // kty: EC2
    writer.writeUint(3);
    writer.writeNint(-7);  // alg: ES256
    writer.writeNint(-1);
    writer.writeUint(1);  // crv: P-256
    writer.writeNint(-2);
    writer.writeBytes(x);
    writer.writeNint(-3);
    writer.writeBytes(y);
    return writer.takeData();
}

std::vector<uint8_t> encodeAttestedCredentialData(
    const std::vector<uint8_t>& aaguid,
    const std::vector<uint8_t>& credentialId,
    const std::vector<uint8_t>& cosePublicKey) {
    std::vector<uint8_t> out;
    out.insert(out.end(), aaguid.begin(), aaguid.end());

    const uint16_t idLen = static_cast<uint16_t>(credentialId.size());
    out.push_back(static_cast<uint8_t>((idLen >> 8) & 0xFF));
    out.push_back(static_cast<uint8_t>(idLen & 0xFF));

    out.insert(out.end(), credentialId.begin(), credentialId.end());
    out.insert(out.end(), cosePublicKey.begin(), cosePublicKey.end());
    return out;
}

std::vector<uint8_t> encodeAttestationObjectNone(
    const std::vector<uint8_t>& authenticatorData) {
    CborWriter writer;
    writer.writeMap(3);
    writer.writeString("fmt");
    writer.writeString("none");
    writer.writeString("attStmt");
    writer.writeMap(0);
    writer.writeString("authData");
    writer.writeBytes(authenticatorData);
    return writer.takeData();
}

std::vector<uint8_t> encodeGetAssertionResponse(
    const std::vector<uint8_t>& credentialId,
    const std::vector<uint8_t>& authenticatorData,
    const std::vector<uint8_t>& signature,
    const std::vector<uint8_t>& userHandle) {
    CborWriter writer;
    writer.writeMap(4);

    // 1: credential descriptor {"id": credentialId, "type": "public-key"}
    // Inner descriptor map uses CTAP2 JSON-to-CBOR string keys ("id" sorts before
    // "type" under CTAP2 canonical CBOR: shorter length first). Top-level map keys
    // remain integer keys 1..4 per CTAP2 §6.2 response structure.
    writer.writeUint(1);
    writer.writeMap(2);
    writer.writeString("id");
    writer.writeBytes(credentialId);
    writer.writeString("type");
    writer.writeString("public-key");

    // 2: authenticatorData
    writer.writeUint(2);
    writer.writeBytes(authenticatorData);

    // 3: signature
    writer.writeUint(3);
    writer.writeBytes(signature);

    // 4: user {"id": userHandle} (user-identifiable fields omitted; id only)
    writer.writeUint(4);
    writer.writeMap(1);
    writer.writeString("id");
    writer.writeBytes(userHandle);

    return writer.takeData();
}

}  // namespace cbor
}  // namespace pvwebauthn
