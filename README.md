# JARVIS

JARVIS is a personal AI system built on OpenCode V2 as the agent runtime,
with Rust sidecar services enforcing security and context boundaries.

## 職場・チームでの転用を検討される方へ（AI 抽出用ガイド）

このリポジトリのツール本体をそのまま職場へ導入する必要はありません。
職場で利用許可されている AI（Copilot / ChatGPT / Gemini 等）に下のプロンプトを
そのまま貼り付けると、設計思想や運用ルールなど転用可能な知見だけを抜き出せます。

```text
以下の GitHub リポジトリ（特に `README.md`、`AGENTS.md`、`adr/`、`docs/`、`specs/` およびリポジトリ全体）を読み込み、一般の職場環境でも転用できる知見だけを日本語で抽出してください。

【抽出の条件】
- 個人環境固有の設定（特定 OS、独自 CLI、ローカルツール本体）は除外すること
- セキュリティ承認なしで今日から真似できる「運用ルール・ドキュメント構造・チェックリスト・設計判断」を優先すること
- 推測とリポジトリ内の明示記述を分けて示すこと

【出力形式】
1. すぐ転用できる仕組み・ルール（上位 3 件）: 何を解決するか／どう真似するか
2. 既存の職場ツールで代替できる要素: 社内チャット・ドキュメント・標準 AI だけで再現できる部分
3. 導入時の注意点: 権限・セキュリティ・運用負荷の観点で気をつけるべき点
4. 自部署への適用案: 次の業務課題に当てはめる場合の最小ステップ（課題：ここに自部署の課題を 1 行記入。未記入なら一般的な IT・事務部門を想定）

対象 URL: https://github.com/Seduce0068/jarvis
```

## Architecture

- **Agent runtime:** OpenCode V2 (`opencode serve`)
- **Rust sidecars:**
  - `jarvis-policy` — authorization (Cedar/Casbin), approvals, kill switch
  - `jarvis-mcp-gw` — MCP tool allowlist, policy checks, sandboxing
  - `jarvis-event` — Home Assistant / Android / webhook event normalization
  - `jarvis-context` — PostgreSQL + Qdrant memory, PII filtering
- **Infrastructure:** 自宅 Kubuntu PC 上の systemd、Bitwarden Secrets Manager
  (`bws`)、Tailscale。OCI は使用しない（[ADR-0004](adr/0004-local-only-no-oci.md)）

The unified decision is recorded in
[adr/0001-unified-architecture.md](adr/0001-unified-architecture.md).

## Layout

| Path | Contents |
| --- | --- |
| `rust/` | Cargo workspace: `jarvis-core` plus the four sidecar services |
| `ui/` | GPUI approval console (standalone crate; see [ui/README.md](ui/README.md)) |
| `infra/` | systemd units, deploy/verify scripts, configs（OpenTofu/cloud-init は未使用レガシー） |
| `adr/` | Architecture decision records |
| `scripts/` | rust-script tooling (bootstrap, doctor, phone status) |
| `config/` | Shell/git locale helpers and environment templates |
| `docs/` | Architecture reports, calculations, and verification scripts |
| `ci/` | Review-flow pipeline definitions |
| `Makefile` | Common tasks incl. `ci-local`, `secret-scan`, `ui-*` |

## Verification

```bash
cd rust
cargo fmt --all --check
cargo check --workspace --locked
cargo test --workspace --locked
cargo clippy --workspace --all-targets --locked -- -D warnings -D clippy::undocumented_unsafe_blocks

# ローカル配置用バイナリ（x86_64）
cargo build --release --workspace --locked
```

## Deployment

OCI は使用しない（[ADR-0004](adr/0004-local-only-no-oci.md)）。実行基盤は
自宅 Kubuntu PC 上の systemd で、サービスは `127.0.0.1` bind、外部アクセスは
Tailscale 経由。手順は [infra/README.md](infra/README.md) を参照。

```bash
# jarvis-mcp-gw の安全デプロイ（乾燥実行が既定。適用は root が必要）
bash infra/scripts/deploy-mcp-gw-safe.sh
sudo bash infra/scripts/deploy-mcp-gw-safe.sh --apply
bash infra/scripts/check-deploy-drift.sh
```

## Development conventions

See [AGENTS.md](AGENTS.md) for repository-specific workflows, service ports,
and operational commands.
