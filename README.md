# nebula-mac-mesh

Scripts to deploy an AWS Nebula P2P lighthouse (`t4g.nano`, UDP `4242`, no Tailscale, no Let's Encrypt) and run distributed `llama.cpp` RPC across Apple Silicon Macs.

## 1. Deploy the AWS subaccount and Nebula lighthouse

Run on your admin Mac (with AWS CLI authenticated to your Organizations + Route53 account and `brew install nebula`):

```zsh
curl -fsSL https://raw.githubusercontent.com/Pensero/nebula-mac-mesh/main/setup-aws.sh | ROOT_DOMAIN="example.com" ACCOUNT_EMAIL="aws+mesh@example.com" bash
```

Optional overrides: `DOMAIN`, `REGION` (`eu-west-1`), `ACCOUNT_NAME` (`nebula-mesh`), `SUBACCOUNT_ID` (reuse an existing subaccount).

## 2. Generate a cert bundle for each Mac

```zsh
curl -fsSL https://raw.githubusercontent.com/Pensero/nebula-mac-mesh/main/add-mac.sh | NODE_NAME="mac1" NODE_IP="192.168.100.11/24" LIGHTHOUSE_IP="1.2.3.4" bash
```

Copy `~/nebula-mesh/<NODE_NAME>` to `~/nebula-mesh/<NODE_NAME>` on the target Mac. Never copy `ca.key`.

## 3. Join the mesh on each Mac

```zsh
curl -fsSL https://raw.githubusercontent.com/Pensero/nebula-mac-mesh/main/join-mac.sh | NODE_NAME="mac1" bash
```

## 4. Run `llama.cpp` RPC across Macs

On each worker Mac:

```zsh
curl -fsSL https://raw.githubusercontent.com/Pensero/nebula-mac-mesh/main/run-worker.sh | bash
```

On the main Mac:

```zsh
curl -fsSL https://raw.githubusercontent.com/Pensero/nebula-mac-mesh/main/run-server.sh | MODEL_PATH="$HOME/models/model.gguf" WORKERS="192.168.100.12:50052" bash
```
