#!/usr/bin/env bash
# =============================================================================
# 25-webhook 证书生成: openssl 自签 CA + 服务端证书(SAN = svc FQDN)
# caBundle 填进 ValidatingWebhookConfiguration —— apiserver 用它验 operator
# 出示的证书; 证书从哪来一目了然(cert-manager 注入器的手工等价物)
# =============================================================================
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"   # 先取绝对路径再 cd(gen_certs 里要切 /tmp)
cd /tmp

NS="platform-system"
CN="microservice-webhook-service.$NS.svc"
DAYS=3650

rm -rf /tmp/webhook-certs && mkdir -p /tmp/webhook-certs && cd /tmp/webhook-certs

openssl genrsa -out ca.key 2048 2>/dev/null
openssl req -x509 -new -nodes -key ca.key -days $DAYS -out ca.crt \
    -subj "/CN=webhook-ca" 2>/dev/null

cat > san.cnf <<EOF
[req]
distinguished_name = dn
[dn]
[ext]
subjectAltName = DNS:$CN,DNS:microservice-webhook-service,DNS:microservice-webhook-service.$NS,DNS:microservice-webhook-service.$NS.svc.cluster.local
EOF

openssl genrsa -out tls.key 2048 2>/dev/null
openssl req -new -key tls.key -subj "/CN=$CN" -out tls.csr 2>/dev/null
openssl x509 -req -in tls.csr -CA ca.crt -CAkey ca.key -CAcreateserial \
    -days $DAYS -out tls.crt -extensions ext -extfile san.cnf 2>/dev/null

echo "证书生成: $(openssl x509 -in tls.crt -noout -text 2>/dev/null | grep -A1 'Subject Alternative Name' | tail -1 | head -c 120)"
CABUNDLE=$(base64 < ca.crt | tr -d '\n')
kubectl --context kind-k8s-learn create namespace $NS --dry-run=client -o yaml | kubectl apply -f - >/dev/null
kubectl --context kind-k8s-learn -n $NS create secret tls microservice-webhook-certs \
    --cert=tls.crt --key=tls.key --dry-run=client -o yaml | kubectl apply -f - >/dev/null
sed "s|CABUNDLE_PLACEHOLDER|$CABUNDLE|" \
    "$SCRIPT_DIR/../deploy/40-validating-webhook-config.yaml.template" \
    | kubectl --context kind-k8s-learn apply -f - >/dev/null
echo "Secret + ValidatingWebhookConfiguration(caBundle) 已就位"
