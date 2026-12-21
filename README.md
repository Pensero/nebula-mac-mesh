# nebula-mac-mesh

One-command distributed `llama.cpp` RPC across Apple Silicon Macs over your own AWS Nebula P2P lighthouse (`t4g.nano`, UDP `4242` + pinned-TLS enroll API on TCP `8443`, no Tailscale, no Let's Encrypt).

Every script prints its planned actions, requires typing `yes` before running, and prints `[step/total]` progress.

## 1. Deploy the AWS lighthouse once (admin Mac)

```zsh
curl -fsSL https://raw.githubusercontent.com/Pensero/nebula-mac-mesh/main/setup-aws.sh | ROOT_DOMAIN="example.com" ACCOUNT_EMAIL="aws+mesh@example.com" bash
```

This prints a single `MESH_JOIN` string (and saves it to `~/nebula-mesh/join.env`). Optional overrides: `DOMAIN`, `REGION` (`eu-west-1`), `ACCOUNT_NAME`, `SUBACCOUNT_ID` (reuse an existing subaccount).

## 2. Run on any worker Mac (1 command)

Enrolls the Mac, starts Nebula in the background, builds `ggml-rpc-server`, and registers as an online worker:

```zsh
curl -fsSL https://raw.githubusercontent.com/Pensero/nebula-mac-mesh/main/worker.sh | MESH_JOIN="PASTE_MESH_JOIN" bash
```

## 3. Run on the main Mac (1 command)

Enrolls the Mac, starts Nebula in the background, auto-discovers all online workers, and starts `llama-server` on `http://127.0.0.1:8080`:

```zsh
curl -fsSL https://raw.githubusercontent.com/Pensero/nebula-mac-mesh/main/server.sh | MESH_JOIN="PASTE_MESH_JOIN" MODEL_PATH="$HOME/models/model.gguf" bash
```
