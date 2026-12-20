#!/usr/bin/env bash
# 生成/检查本机自签 TLS 证书（127.0.0.1）。
# 优先用 openssl 命令；没有 openssl 或它不支持 -addext 时，用 node 的 crypto 生成。
# 用法: bash ensure-tls.sh [tls目录]  → 成功时目录下存在 key.pem / cert.pem
set -euo pipefail
TLS_DIR="${1:-${CHEN_TLS_DIR:-$HOME/.config/chen/tls}}"

cert_valid() {
  [ -s "$TLS_DIR/key.pem" ] && [ -s "$TLS_DIR/cert.pem" ] || return 1
  if command -v node >/dev/null 2>&1; then
    # 必须可解析、未过期，并且是 CA:TRUE（CA:FALSE 的自签叶子不能被当作根 CA 信任）
    node -e '
      const fs=require("fs"), crypto=require("crypto");
      try {
        const c=new crypto.X509Certificate(fs.readFileSync(process.argv[1]));
        const now=Date.now();
        if (!c.ca) process.exit(2);
        if (!(Date.parse(c.validFrom) <= now && now <= Date.parse(c.validTo))) process.exit(3);
      } catch(e) { process.exit(1); }
    ' "$TLS_DIR/cert.pem" >/dev/null 2>&1 || return 1
  fi
  if command -v openssl >/dev/null 2>&1; then
    # 同时验证证书可解析、未过期、CA:TRUE（坏的 notAfter 会在 checkend 失败）
    openssl x509 -in "$TLS_DIR/cert.pem" -noout -checkend 0 >/dev/null 2>&1 || return 1
    openssl x509 -in "$TLS_DIR/cert.pem" -noout -text 2>/dev/null | grep -q "CA:TRUE" || return 1
  fi
  return 0
}

if cert_valid; then
  exit 0
fi
rm -f "$TLS_DIR/key.pem" "$TLS_DIR/cert.pem"
mkdir -p "$TLS_DIR"

gen_with_openssl() {
  command -v openssl >/dev/null 2>&1 || return 1
  local ext
  ext="$(mktemp 2>/dev/null || echo "$TLS_DIR/ext.$$.cnf")"
  cat > "$ext" <<'EOF'
basicConstraints=CA:FALSE
keyUsage=digitalSignature,keyEncipherment
extendedKeyUsage=serverAuth
subjectAltName=IP:127.0.0.1,DNS:localhost
EOF
  if openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -subj "/CN=127.0.0.1" \
       -addext "subjectAltName=IP:127.0.0.1,DNS:localhost" \
       -keyout "$TLS_DIR/key.pem" -out "$TLS_DIR/cert.pem" >/dev/null 2>&1; then
    rm -f "$ext"; return 0
  fi
  # 老版本 openssl（如 Termux）可能没有 -addext，用配置文件
  if openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -subj "/CN=127.0.0.1" \
       -config <(printf '[req]\ndistinguished_name=dn\nx509_extensions=v3\nprompt=no\n[dn]\nCN=127.0.0.1\n[v3]\nsubjectAltName=IP:127.0.0.1,DNS:localhost\nbasicConstraints=CA:FALSE\nkeyUsage=digitalSignature,keyEncipherment\nextendedKeyUsage=serverAuth\n') \
       -keyout "$TLS_DIR/key.pem" -out "$TLS_DIR/cert.pem" >/dev/null 2>&1; then
    rm -f "$ext"; return 0
  fi
  rm -f "$ext" "$TLS_DIR/key.pem" "$TLS_DIR/cert.pem"
  return 1
}

gen_with_node() {
  command -v node >/dev/null 2>&1 || return 1
  TLS_DIR="$TLS_DIR" node -e '
    const fs=require("fs"), crypto=require("crypto"), path=require("path");
    const dir=process.env.TLS_DIR;
    // 用 ASN.1 DER 手工拼一个自签 X.509 v3 证书（SAN: IP 127.0.0.1, DNS localhost）
    const { generateKeyPairSync } = crypto;
    const { publicKey, privateKey } = generateKeyPairSync("rsa", { modulusLength: 2048 });
    const pubDer = publicKey.export({ type: "spki", format: "der" });
    // 从 SPKI 中取出 RSAPublicKey（BIT STRING 内容）
    // SPKI = seq( algId, bitString(RSAPublicKey) )
    function derLen(n){ if(n<0x80) return Buffer.from([n]); const b=[]; while(n>0){ b.unshift(n&0xff); n>>>=8; } return Buffer.from([0x80|b.length, ...b]); }
    function derTag(tag, content){ return Buffer.concat([Buffer.from([tag]), derLen(content.length), content]); }
    function derInt(buf){ let b=buf; if(b[0]&0x80) b=Buffer.concat([Buffer.from([0]), b]); return derTag(0x02, b); }
    function derOid(oid){ const parts=oid.split(".").map(Number); const out=[parts[0]*40+parts[1]]; for(let i=2;i<parts.length;i++){ let v=parts[i], enc=[]; enc.unshift(v&0x7f); v>>>=7; while(v>0){ enc.unshift((v&0x7f)|0x80); v>>>=7; } out.push(...enc); } return derTag(0x06, Buffer.from(out)); }
    function derSeq(arr){ return derTag(0x30, Buffer.concat(arr)); }
    function derSet(arr){ return derTag(0x31, Buffer.concat(arr)); }
    function derNull(){ return Buffer.from([0x05,0x00]); }
    function derUTF8(s){ return derTag(0x0c, Buffer.from(s,"utf8")); }
    function derBitString(buf){ return derTag(0x03, Buffer.concat([Buffer.from([0]), buf])); }
    function derTime(d){
      const iso=d.toISOString(); const y=iso.slice(0,4);
      const body=iso.slice(5,7)+iso.slice(8,10)+iso.slice(11,13)+iso.slice(14,16)+iso.slice(17,19)+"Z";
      if(y >= "1950" && y <= "2049") return derTag(0x17, Buffer.from(iso.slice(2,4)+body,"ascii"));
      return derTag(0x18, Buffer.from(y+body,"ascii"));
    }
    // 解析 SPKI: 取 BIT STRING 内容
    function parseSpki(der){
      let i=0; function readLen(){ let b=der[i++]; if(b<0x80) return b; let n=b&0x7f, v=0; while(n--) v=(v<<8)|der[i++]; return v; }
      if(der[i++]!==0x30) throw new Error("spki"); readLen();
      if(der[i++]!==0x30) throw new Error("alg"); const algLen=readLen(); i+=algLen;
      if(der[i++]!==0x03) throw new Error("bit"); const bitLen=readLen(); const unused=der[i++]; return der.subarray(i, i+bitLen-1);
    }
    const rsaPub = parseSpki(pubDer);
    const serial = derInt(crypto.randomBytes(8));
    const sigAlg = derSeq([derOid("1.2.840.113549.1.1.11"), derNull()]);
    const name = derSeq([derSet([derSeq([derOid("2.5.4.3"), derUTF8("127.0.0.1")])])]);
    const now = new Date(); const from = new Date(now.getTime()-86400000); const to = new Date(now.getTime()+3650*86400000);
    const validity = derSeq([derTime(from), derTime(to)]);
    const spki = derSeq([derSeq([derOid("1.2.840.113549.1.1.1"), derNull()]), derBitString(rsaPub)]);
    // 扩展（每项：OID + OCTET STRING(DER 编码的 extnValue)）
    // 注意 Extension ::= SEQUENCE { extnID OID, critical BOOLEAN DEFAULT FALSE, extnValue OCTET STRING }
    const san = derSeq([derOid("2.5.29.17"), derTag(0x04, derSeq([derTag(0x87, Buffer.from([127,0,0,1])), derTag(0x82, Buffer.from("localhost"))]))]);
    const bc = derSeq([derOid("2.5.29.19"), derTag(0x01, Buffer.from([0xff])), derTag(0x04, derSeq([derTag(0x01, Buffer.from([0xff]))]))]); // CA:TRUE
    const ku = derSeq([derOid("2.5.29.15"), derTag(0x01, Buffer.from([0xff])), derTag(0x04, derTag(0x03, Buffer.from([0x01, 0xa4])))]); // digitalSignature|keyEncipherment|keyCertSign
    const extku = derSeq([derOid("2.5.29.37"), derTag(0x04, derSeq([derOid("1.3.6.1.5.5.7.3.1")]))]);
    const exts = derSeq([san, bc, ku, extku]);
    const tbs = derSeq([derTag(0xa0, derInt(Buffer.from([2]))), serial, sigAlg, name, validity, name, spki, derTag(0xa3, exts)]);
    const sig = crypto.sign("sha256", tbs, privateKey);
    const cert = derSeq([tbs, sigAlg, derBitString(sig)]);
    function pem(buf, label){ const b64=buf.toString("base64").match(/.{1,64}/g).join("\n"); return "-----BEGIN "+label+"-----\n"+b64+"\n-----END "+label+"-----\n"; }
    fs.writeFileSync(path.join(dir,"key.pem"), privateKey.export({type:"pkcs8",format:"pem"}), {mode:0o600});
    fs.writeFileSync(path.join(dir,"cert.pem"), pem(cert,"CERTIFICATE"), {mode:0o644});
  '
}

if ! gen_with_openssl; then
  if ! gen_with_node; then
    echo "[ensure-tls] 无法生成 TLS 证书（缺 openssl 和 node）" >&2
    exit 1
  fi
fi
chmod 600 "$TLS_DIR/key.pem" 2>/dev/null || true
chmod 644 "$TLS_DIR/cert.pem" 2>/dev/null || true
exit 0
