<p align="center">
  <img src="images/icon.png" width="128" height="128" alt="Waygate アイコン" />
</p>

<h1 align="center">Waygate</h1>

<p align="center">
  <strong>Mac をローカルネットワーク上のあらゆるデバイス向けのスマートな LAN &amp; VPN ゲートウェイに。</strong>
</p>

<p align="center">
  <a href="../README.md">English</a> · <a href="README.zh-CN.md">简体中文</a> · <strong>日本語</strong> · <a href="README.ru.md">Русский</a>
</p>

---

**Waygate** は macOS 標準の `pf` ファイアウォールと NAT を使い、Mac のインターネット接続（有効な VPN やトンネルを含む）を同じ LAN 上の他のデバイスへ共有できる軽量なネイティブ macOS アプリです。

各デバイスに VPN アプリを入れたりルーターのファームウェアを書き換えたりすることなく、**iPhone、iPad、Apple TV、PS5、Xbox、Android、Windows、Linux マシン**の通信を数秒で Mac の VPN 経由にできます。

<p align="center">
  <img src="images/overview-dark.png" width="840" alt="Waygate メイン画面 — 有効な VPN ゲートウェイと Mac のネットワーク" />
</p>

## Waygate を作った理由

自宅では Mac と複数の Linux マシンを併用しており、Mac 上で複数の VPN を動かしています。すべての Linux マシンに VPN クライアントを入れて管理したり設定を残したりしたくなかったため、VPN は Mac に集約して他のマシンを Mac 経由でルーティングする方がずっとクリーンだと考えました。また東アジアを旅している間も、ルーターを触らずアプリも追加せずに、同じ Wi-Fi 上のスマホやタブレット、テレビへ一時的に Mac の VPN を共有したい場面が何度もありました。Waygate はその両方を 1 つのネイティブ macOS アプリで解決します。

## 主な機能

- **あらゆる LAN デバイスに対応** — iPhone、iPad、Android、Windows、Apple TV、PS5、Xbox、Linux。コピー可能な設定値とプラットフォーム別の手順ガイドを内蔵。
- **デバイスごとの経路指定** — デフォルトの「Macと同じ」に加え、デバイスごとに許可する VPN・トンネル・物理インターフェースを優先順位付きで指定可能（`pf route-to` + NAT）。
- **フェイルクローズ型キルスイッチ** — VPN が切断された場合、管理対象デバイスがプロバイダ直結へ漏れるのを即座にブロック。
- **Linux のワンクリック自動設定＆ロールバック** — SSH 経由で NetworkManager を自動構成（180 秒の自動ロールバック安全装置付き）＋ワンクリックで SSH ターミナルを起動。
- **メニューバーでのバックグラウンド実行** — ウィンドウを閉じてもメニューバーに常駐し、専用アイコンとデバイス別スイッチですぐ操作可能。
- **システムに永続的な痕跡を残さない** — 再起動をまたぐ常駐デーモンや `sudoers` の変更なし、`/etc/pf.conf` も一切変更せず、終了時に自動で復元。
- **4言語対応のネイティブ UI** — 外部依存ゼロの純粋な SwiftUI（macOS Liquid Glass 対応）。再起動なしで **English / Русский / 简体中文 / 日本語** を即座に切替可能。

## スクリーンショット

<table>
  <tr>
    <td align="center" width="66%">
      <img src="images/device-routing-dark.png" alt="デバイスごとのルーティングとキルスイッチ設定" />
      <br />
      <sub><strong>デバイス別ルーティング &amp; キルスイッチ</strong> — 許可 VPN の選択、外部 IP の確認、ワンクリック SSH 起動</sub>
    </td>
    <td align="center" width="34%">
      <img src="images/menubar-dark.png" width="260" alt="Waygate メニューバーポップオーバー" />
      <br />
      <sub><strong>メニューバー常駐モード</strong> — バックグラウンドで静かに動作し、すぐ切替可能</sub>
    </td>
  </tr>
</table>

## ダウンロードとインストール

### 方法 1：ビルド済み DMG（Universal — Apple Silicon & Intel 対応）

1. [**Releases**](https://github.com/blitzederich/waygate/releases) から最新の `Waygate-*.dmg` をダウンロードします。
2. **Waygate.app** を **アプリケーション（Applications）** にドラッグします。
3. **初回起動時（未公証ベータ版）：** ベータ版は ad-hoc 署名のため、初回のみターミナルで以下を実行して検疫属性を削除してください：

   ```bash
   xattr -cr /Applications/Waygate.app
   ```

   その後、通常どおり **Waygate** を起動できます。

### 方法 2：ソースからビルド

macOS 13 以降と Xcode / Swift Command Line Tools が必要です：

```bash
git clone https://github.com/blitzederich/waygate.git
cd waygate
./build.sh --install
open ~/Applications/Waygate.app
```

## セキュリティとプライバシー

- **完全ローカル動作・テレメトリゼロ** — アカウント不要、外部送信なし。
- **一時的な root ヘルパー** — 起動前に `gateway-core.sh` の SHA-256 を検証し、終了・クラッシュ時に `waygate` アンカーと `sysctl` を自動復元。
- **パスワード非保存** — Linux 設定時の SSH/sudo パスワードはメモリ上のみで扱い、ディスクやログには一切保存しません。

詳細な技術仕様は [ARCHITECTURE.md](ARCHITECTURE.md) をご覧ください。

## フィードバック・貢献

もしバグや特定の VPN・デバイスでの不具合、不自然な日本語訳にお気づきの点、あるいは改善のアイデアなどがありましたら、ぜひお気軽に [Issue](https://github.com/blitzederich/waygate/issues) や Pull Request にてお知らせください。どんな小さなフィードバックや翻訳のご提案も大変ありがたく思っております。皆さまと一緒に、より使いやすく頼れるアプリへ育てていければ嬉しいです。

## ライセンス

[MIT](../LICENSE)
