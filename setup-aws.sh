#!/usr/bin/env bash
set -euo pipefail

if [ -z "${ROOT_DOMAIN:-}" ] || [ -z "${ACCOUNT_EMAIL:-}" ]; then
  echo "Usage: ROOT_DOMAIN=example.com ACCOUNT_EMAIL=aws+mesh@example.com [DOMAIN=mesh.example.com] [REGION=eu-west-1] [ACCOUNT_NAME=nebula-mesh] [SUBACCOUNT_ID=...] $0" >&2
  exit 1
fi

DOMAIN="${DOMAIN:-mesh.${ROOT_DOMAIN}}"
REGION="${REGION:-eu-west-1}"
ACCOUNT_NAME="${ACCOUNT_NAME:-nebula-mesh}"
MESH_NAME="${MESH_NAME:-nebula-mesh}"
MESH_DIR="${MESH_DIR:-$HOME/nebula-mesh}"
NEBULA_VERSION="${NEBULA_VERSION:-v1.12.0}"
ENROLL_PORT="${ENROLL_PORT:-8443}"
REPO_RAW_BASE="${REPO_RAW_BASE:-https://raw.githubusercontent.com/Pensero/nebula-mac-mesh/main}"

echo "Planned actions:"
echo "  1. Install nebula via Homebrew if nebula-cert is missing"
echo "  2. Create or reuse Nebula CA, lighthouse cert (192.168.100.1/24), TLS cert, and join token in ${MESH_DIR}"
if [ -z "${SUBACCOUNT_ID:-}" ]; then
  echo "  3. Create AWS Organizations subaccount '${ACCOUNT_NAME}' (${ACCOUNT_EMAIL})"
else
  echo "  3. Reuse existing AWS subaccount ${SUBACCOUNT_ID}"
fi
echo "  4. Assume OrganizationAccountAccessRole in ${REGION} and wait for default VPC"
echo "  5. Create or reuse security group 'nebula-lighthouse-sg' (inbound UDP 4242 + TCP ${ENROLL_PORT})"
echo "  6. Reuse or allocate 1 Elastic IP, replace any existing 'nebula-lighthouse' EC2, and launch 1 t4g.nano running Nebula ${NEBULA_VERSION} + auto-enroll API"
echo "  7. Upsert Route53 A record ${DOMAIN} -> Elastic IP in hosted zone ${ROOT_DOMAIN} and save MESH_JOIN to ${MESH_DIR}/join.env"
echo ""
printf "Type 'yes' to proceed: " > /dev/tty
read -r CONFIRM < /dev/tty
if [ "$CONFIRM" != "yes" ]; then
  echo "Aborted. No changes were made."
  exit 1
fi

echo "[1/7] Checking dependencies (aws, nebula-cert, openssl, base64)..."
if ! command -v nebula-cert >/dev/null 2>&1; then
  if command -v brew >/dev/null 2>&1; then
    brew install nebula
  else
    echo "Missing required command: nebula-cert (install nebula first)" >&2
    exit 1
  fi
fi

for bin in aws nebula-cert openssl base64; do
  if ! command -v "$bin" >/dev/null 2>&1; then
    echo "Missing required command: $bin" >&2
    exit 1
  fi
done

echo "[2/7] Preparing Nebula CA, lighthouse cert, TLS cert, and join token in ${MESH_DIR}..."
mkdir -p "$MESH_DIR"
cd "$MESH_DIR"
if [ ! -f ca.crt ]; then
  nebula-cert ca -name "$MESH_NAME"
fi
rm -f lighthouse.crt lighthouse.key
nebula-cert sign -name "lighthouse" -ip "192.168.100.1/24"

if [ ! -f enroll.crt ] || [ ! -f enroll.key ]; then
  openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes \
    -keyout enroll.key -out enroll.crt -days 3650 -subj "/CN=${DOMAIN}" 2>/dev/null
  chmod 600 enroll.key
fi
TLS_PIN="sha256//$(openssl x509 -in enroll.crt -pubkey -noout | openssl pkey -pubin -outform der | openssl dgst -sha256 -binary | openssl enc -base64)"

if [ ! -f join_token ]; then
  openssl rand -hex 24 > join_token
  chmod 600 join_token
fi
JOIN_TOKEN=$(cat join_token)

HOSTED_ZONE_ID=$(aws route53 list-hosted-zones-by-name --dns-name "$ROOT_DOMAIN" --query "HostedZones[0].Id" --output text | sed 's|/hostedzone/||')
if [ -z "$HOSTED_ZONE_ID" ] || [ "$HOSTED_ZONE_ID" = "None" ]; then
  echo "Route53 hosted zone not found for $ROOT_DOMAIN" >&2
  exit 1
fi

if [ -z "${SUBACCOUNT_ID:-}" ]; then
  echo "[3/7] Creating AWS subaccount '${ACCOUNT_NAME}' (${ACCOUNT_EMAIL})..."
  REQ_ID=$(aws organizations create-account --email "$ACCOUNT_EMAIL" --account-name "$ACCOUNT_NAME" --query "CreateAccountStatus.Id" --output text)
  echo "      Request ID: ${REQ_ID}"

  while true; do
    STATE=$(aws organizations describe-create-account-status --create-account-request-id "$REQ_ID" --query "CreateAccountStatus.State" --output text)
    if [ "$STATE" = "SUCCEEDED" ]; then
      break
    elif [ "$STATE" = "FAILED" ]; then
      aws organizations describe-create-account-status --create-account-request-id "$REQ_ID" >&2
      exit 1
    fi
    sleep 5
  done

  SUBACCOUNT_ID=$(aws organizations describe-create-account-status --create-account-request-id "$REQ_ID" --query "CreateAccountStatus.AccountId" --output text)
  echo "      Created subaccount: ${SUBACCOUNT_ID}"
  sleep 10
else
  echo "[3/7] Reusing existing AWS subaccount ${SUBACCOUNT_ID}..."
fi

echo "[4/7] Assuming OrganizationAccountAccessRole and waiting for default VPC in ${REGION}..."
read -r SUB_KEY SUB_SECRET SUB_TOKEN <<EOF_CREDS
$(aws sts assume-role --role-arn "arn:aws:iam::${SUBACCOUNT_ID}:role/OrganizationAccountAccessRole" --role-session-name nebula-setup --query "Credentials.[AccessKeyId,SecretAccessKey,SessionToken]" --output text)
EOF_CREDS

sub_aws() {
  AWS_ACCESS_KEY_ID="$SUB_KEY" AWS_SECRET_ACCESS_KEY="$SUB_SECRET" AWS_SESSION_TOKEN="$SUB_TOKEN" aws --region "$REGION" "$@"
}

VPC_ID=""
for _ in $(seq 1 30); do
  if VPC_ID=$(sub_aws ec2 describe-vpcs --filters "Name=is-default,Values=true" --query "Vpcs[0].VpcId" --output text 2>/dev/null) && [ -n "$VPC_ID" ] && [ "$VPC_ID" != "None" ]; then
    break
  fi
  sleep 10
done
if [ -z "$VPC_ID" ] || [ "$VPC_ID" = "None" ]; then
  echo "Default VPC not ready yet in ${SUBACCOUNT_ID}. Re-run with SUBACCOUNT_ID=${SUBACCOUNT_ID}." >&2
  exit 1
fi
SUBNET_ID=$(sub_aws ec2 describe-subnets --filters "Name=vpc-id,Values=${VPC_ID}" --query "Subnets[0].SubnetId" --output text)
echo "      Using VPC ${VPC_ID}, subnet ${SUBNET_ID}"

echo "[5/7] Creating or reusing security group 'nebula-lighthouse-sg' (UDP 4242 + TCP ${ENROLL_PORT})..."
SG_ID=$(sub_aws ec2 describe-security-groups --filters "Name=group-name,Values=nebula-lighthouse-sg" "Name=vpc-id,Values=${VPC_ID}" --query "SecurityGroups[0].GroupId" --output text 2>/dev/null || true)
if [ -z "$SG_ID" ] || [ "$SG_ID" = "None" ]; then
  SG_ID=$(sub_aws ec2 create-security-group --group-name nebula-lighthouse-sg --description "Nebula UDP 4242 and enroll TCP ${ENROLL_PORT}" --vpc-id "$VPC_ID" --query "GroupId" --output text)
fi
sub_aws ec2 authorize-security-group-ingress --group-id "$SG_ID" --protocol udp --port 4242 --cidr 0.0.0.0/0 > /dev/null 2>&1 || true
sub_aws ec2 authorize-security-group-ingress --group-id "$SG_ID" --protocol tcp --port "$ENROLL_PORT" --cidr 0.0.0.0/0 > /dev/null 2>&1 || true
echo "      Security group: ${SG_ID}"

echo "[6/7] Preparing Elastic IP and launching t4g.nano with Nebula ${NEBULA_VERSION} + auto-enroll API..."
EIP_INFO=$(sub_aws ec2 describe-addresses --query "Addresses[0].[AllocationId,PublicIp]" --output text 2>/dev/null || true)
if [ -n "$EIP_INFO" ] && [ "$EIP_INFO" != "None	None" ] && [ "$EIP_INFO" != "None" ]; then
  read -r EIP_ALLOC EIP_PUBLIC <<EOF_EIP
${EIP_INFO}
EOF_EIP
  echo "      Reusing existing Elastic IP: ${EIP_PUBLIC}"
else
  read -r EIP_ALLOC EIP_PUBLIC <<EOF_EIP
$(sub_aws ec2 allocate-address --domain vpc --query "[AllocationId,PublicIp]" --output text)
EOF_EIP
  echo "      Allocated Elastic IP: ${EIP_PUBLIC}"
fi

OLD_INSTANCES=$(sub_aws ec2 describe-instances --filters "Name=tag:Name,Values=nebula-lighthouse" "Name=instance-state-name,Values=running,pending,stopped" --query "Reservations[].Instances[].InstanceId" --output text 2>/dev/null || true)
if [ -n "$OLD_INSTANCES" ] && [ "$OLD_INSTANCES" != "None" ]; then
  echo "      Terminating previous lighthouse instance(s): ${OLD_INSTANCES}"
  sub_aws ec2 terminate-instances --instance-ids $OLD_INSTANCES > /dev/null
fi

if ! sub_aws iam get-instance-profile --instance-profile-name nebula-lighthouse-profile >/dev/null 2>&1; then
  sub_aws iam create-role --role-name nebula-lighthouse-role --assume-role-policy-document '{
    "Version": "2012-10-17",
    "Statement": [{
      "Effect": "Allow",
      "Principal": {"Service": "ec2.amazonaws.com"},
      "Action": "sts:AssumeRole"
    }]
  }' > /dev/null 2>&1 || true
  sub_aws iam attach-role-policy --role-name nebula-lighthouse-role --policy-arn arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore || true
  sub_aws iam create-instance-profile --instance-profile-name nebula-lighthouse-profile > /dev/null
  sub_aws iam add-role-to-instance-profile --instance-profile-name nebula-lighthouse-profile --role-name nebula-lighthouse-role
  sleep 10
fi

AMI_ID=$(sub_aws ssm get-parameter --name /aws/service/canonical/ubuntu/server/24.04/stable/current/arm64/hvm/ebs-gp3/ami-id --query "Parameter.Value" --output text)

CA_B64=$(base64 < "$MESH_DIR/ca.crt" | tr -d '\n')
CA_KEY_B64=$(base64 < "$MESH_DIR/ca.key" | tr -d '\n')
CERT_B64=$(base64 < "$MESH_DIR/lighthouse.crt" | tr -d '\n')
KEY_B64=$(base64 < "$MESH_DIR/lighthouse.key" | tr -d '\n')
ENROLL_CRT_B64=$(base64 < "$MESH_DIR/enroll.crt" | tr -d '\n')
ENROLL_KEY_B64=$(base64 < "$MESH_DIR/enroll.key" | tr -d '\n')

USERDATA_FILE=$(mktemp)
trap 'rm -f "$USERDATA_FILE"' EXIT

cat <<USERDATA > "$USERDATA_FILE"
#!/bin/bash
set -euo pipefail
curl -fsSL "https://github.com/slackhq/nebula/releases/download/${NEBULA_VERSION}/nebula-linux-arm64.tar.gz" -o /tmp/nebula.tar.gz
tar -xzf /tmp/nebula.tar.gz -C /usr/local/bin nebula nebula-cert
chmod +x /usr/local/bin/nebula /usr/local/bin/nebula-cert
rm -f /tmp/nebula.tar.gz
curl -fsSL "${REPO_RAW_BASE}/enroll-server.py" -o /usr/local/bin/nebula-enroll.py
chmod +x /usr/local/bin/nebula-enroll.py
mkdir -p /etc/nebula /var/lib/nebula-enroll
echo "${CA_B64}" | base64 -d > /etc/nebula/ca.crt
echo "${CA_KEY_B64}" | base64 -d > /etc/nebula/ca.key
echo "${CERT_B64}" | base64 -d > /etc/nebula/host.crt
echo "${KEY_B64}" | base64 -d > /etc/nebula/host.key
echo "${ENROLL_CRT_B64}" | base64 -d > /etc/nebula/enroll.crt
echo "${ENROLL_KEY_B64}" | base64 -d > /etc/nebula/enroll.key
chmod 600 /etc/nebula/ca.key /etc/nebula/host.key /etc/nebula/enroll.key
cat <<NCONF > /etc/nebula/config.yml
pki:
  ca: /etc/nebula/ca.crt
  cert: /etc/nebula/host.crt
  key: /etc/nebula/host.key
static_host_map: {}
lighthouse:
  am_lighthouse: true
  interval: 60
listen:
  host: 0.0.0.0
  port: 4242
punchy:
  punch: true
  respond: true
tun:
  disabled: false
  dev: nebula1
  mtu: 1100
logging:
  level: info
  format: text
firewall:
  outbound:
    - port: any
      proto: any
      host: any
  inbound:
    - port: any
      proto: icmp
      host: any
NCONF
cat <<UNIT > /etc/systemd/system/nebula-lighthouse.service
[Unit]
Description=Nebula Lighthouse
After=network-online.target
Wants=network-online.target

[Service]
ExecStart=/usr/local/bin/nebula -config /etc/nebula/config.yml
Restart=always
RestartSec=3

[Install]
WantedBy=multi-user.target
UNIT
cat <<EUNIT > /etc/systemd/system/nebula-enroll.service
[Unit]
Description=Nebula Auto-Enroll and Worker Discovery API
After=network-online.target
Wants=network-online.target

[Service]
Environment="JOIN_TOKEN=${JOIN_TOKEN}"
Environment="LIGHTHOUSE_IP=${EIP_PUBLIC}"
Environment="ENROLL_PORT=${ENROLL_PORT}"
ExecStart=/usr/bin/python3 /usr/local/bin/nebula-enroll.py
Restart=always
RestartSec=3

[Install]
WantedBy=multi-user.target
EUNIT
systemctl daemon-reload
systemctl enable --now nebula-lighthouse nebula-enroll
USERDATA

INSTANCE_ID=$(sub_aws ec2 run-instances \
  --image-id "$AMI_ID" \
  --instance-type t4g.nano \
  --subnet-id "$SUBNET_ID" \
  --security-group-ids "$SG_ID" \
  --iam-instance-profile Name=nebula-lighthouse-profile \
  --associate-public-ip-address \
  --user-data "file://${USERDATA_FILE}" \
  --tag-specifications 'ResourceType=instance,Tags=[{Key=Name,Value=nebula-lighthouse}]' \
  --query "Instances[0].InstanceId" --output text)

echo "      Waiting for EC2 ${INSTANCE_ID} to reach running state..."
sub_aws ec2 wait instance-running --instance-ids "$INSTANCE_ID"
sub_aws ec2 associate-address --instance-id "$INSTANCE_ID" --allocation-id "$EIP_ALLOC" --allow-reassociation > /dev/null
echo "      Associated Elastic IP ${EIP_PUBLIC} with ${INSTANCE_ID}"

echo "[7/7] Upserting Route53 A record ${DOMAIN} -> ${EIP_PUBLIC} and saving join config..."
aws route53 change-resource-record-sets --hosted-zone-id "$HOSTED_ZONE_ID" --change-batch "{
  \"Changes\": [{
    \"Action\": \"UPSERT\",
    \"ResourceRecordSet\": {
      \"Name\": \"${DOMAIN}\",
      \"Type\": \"A\",
      \"TTL\": 60,
      \"ResourceRecords\": [{\"Value\": \"${EIP_PUBLIC}\"}]
    }
  }]
}" > /dev/null

MESH_JOIN="https://${DOMAIN}:${ENROLL_PORT}|${JOIN_TOKEN}|${TLS_PIN}"
printf 'export MESH_JOIN="%s"\n' "$MESH_JOIN" > "${MESH_DIR}/join.env"
chmod 600 "${MESH_DIR}/join.env"

echo "DONE"
echo "SUBACCOUNT_ID=${SUBACCOUNT_ID}"
echo "INSTANCE_ID=${INSTANCE_ID}"
echo "LIGHTHOUSE_IP=${EIP_PUBLIC}"
echo "LIGHTHOUSE_DNS=${DOMAIN}"
echo "MESH_JOIN=${MESH_JOIN}"
echo "Saved to ${MESH_DIR}/join.env"
