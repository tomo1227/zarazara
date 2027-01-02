# zarazara

写真ノイズ除去アプリの開発版です。RAW・JPEG・PNG・TIFF向けのRust製CPUエンジンとCLIを試せます。完成版ではありません。GPUで動くニューラルネットワーク（DnCNN・FFDNet・DRUNetと、RAW専用のPro RAW Denoise（YONDの重みを使用）・学習型ノンローカル）はアプリだけで使えます。

## iOSアプリを使う

Rust製エンジンをC FFI経由で呼び出すSwiftUIアプリです。写真ライブラリから選んだ画像（複数可）にノイズ除去を適用し、処理前後をスライダーで比較できます。Xcode 27以降とiOS 27.0以降のシミュレーターまたは実機が必要です。

```sh
make build   # iOS向けにビルド（Rustのスタティックライブラリをリンク）
make test    # iPhoneシミュレーターでテストを実行
```

ライブラリは `target/<triple>/<profile>/libdenoise_ffi.a` を参照します。トリプルは `aarch64-apple-ios`（実機）と `aarch64-apple-ios-sim`（シミュレーター）に対応し、既定の構成ではデバッグビルドを参照します。処理が極端に遅くならないよう、デバッグビルドも最適化（`opt-level = 3`）しています。`--release` でビルドしたライブラリを使う場合は `RUST_PROFILE_DIR=release` を指定します。ライブラリが存在しない場合は先に `cargo build -p denoise-ffi --target <triple>` を実行します。

表示は日本語と英語に対応しています。端末の言語設定に従い、どちらにも当てはまらない場合は英語で表示します。

操作は写真を追加する → 一覧で写真を押す → アルゴリズムとパラメータを調整 → 「ノイズを除去」 → 「保存」、の順です。iPhoneでは写真アプリに、Macでは選んだ場所のファイルに保存します。「保存」を長押しすると、形式とビット数を選べます。形式はDNG（16ビット）、PNG・TIFF・PSD（8・16ビット。PSDはレイヤーなし）、HEIC（8・10ビット）、JPEG（8ビット）です。選んだ形式とビット数は「共有」にも使われ、次の起動後も残ります。写真ライブラリのRAWファイルも選べます。RAWとJPEGが1枚にまとまった写真では、JPEGが読み込まれます。デコードは8ビットに丸められる場合があります。CGImage経由のためアルファは乗算済みとして扱われ、不透明な写真では差が出ません。

起動時には、球からこぼれた粒がアプリ名になる約2.8秒のアニメーションを表示します。画面を押すと飛ばせます。端末の「視差効果を減らす」がオンのときは、動きのない短い表示になります。

最初の画面は、追加した写真だけの一覧です。写真は一度に複数選べます。写真を押すと編集画面が開き、下に並ぶサムネイルで別の写真に切り替えられます。処理は1枚ずつで、一覧に戻ったり別の写真へ切り替えたりしても続きます。一覧の写真は、状態、形式、ISO、カメラで絞り込めます。「表示オプション」では、写真の大きさと、写真の上に出すファイル名や撮影情報を選べます。写真の大きさは2本指のピンチでも変えられます。ファイル名と撮影情報は、iPhoneでは2本指のタップ、MacではIキーでまとめて表示・非表示を切り替えられます。一覧から外すには、写真を長押し（Macでは右クリック）して「取り除く」を選びます。元のファイルは削除しません。

追加した写真はアプリ内にコピーを保存し、次の起動時に自動で開きます。処理結果も、写真ごとに最後の1件が残ります。結果は圧縮せずに保存するため、2400万画素の写真1枚で約190MBを使います。写真を一覧から取り除くと、結果も削除します。設定は保存しません。

編集画面では、次の操作ができます。拡大・縮小と移動は処理前の写真でも使えます。

- 1本指のタップかドラッグで境界線を動かします。拡大中も同じです。Macではクリックかドラッグで動かします。
- 2本指のピンチで拡大・縮小し、拡大中は2本指のドラッグで写真を移動します。Macではトラックパッドの2本指スクロールで移動します。
- 拡大中はパネルの上部に倍率が表示されます。押すと元の表示に戻ります。Macではスペースキーでも戻せます。
- Macでは左右の矢印キーで前後の写真に切り替えられます。最初の一覧では、矢印キーで写真を選び、Returnキーで開きます。
- 右上の「白黒」で処理前後を白黒で比較します。MacではOptionキーを単独で押して離しても切り替えられます。
- パネルの「情報」タブに、処理に使った設定、処理時間、撮影情報を表示します。MacではIキーでも「設定」と切り替えられます。
- 設定を変えて処理し直すと、「情報」タブで比較対象を「前回の結果」に切り替えられます。拡大位置はそのまま残ります。全体表示では設定による差がほとんど見えないため、拡大して比べてください。

### マニュアル

アプリの使い方は、アプリ内のマニュアルで読めます。Macでは「ヘルプ」メニューの「ZaraZaraマニュアル」（⌘?）、iPhoneとiPadでは一覧の「その他」にある「マニュアル」から開きます。本文は [日本語版](ZaraZara/Resources/ja.lproj/Manual.html) と [英語版](ZaraZara/Resources/en.lproj/Manual.html) に分かれています。機能を変えたときは両方を直してください。

### ZaraZara Pro

次の機能は、サブスクリプション「ZaraZara Pro」に登録すると使えます。それ以外の機能は無料です。

- Pro RAW Denoise、学習型ノンローカル、DRUNetによるノイズ除去
- 「すべて処理」（手法と強さを選び、まだ処理していない写真を1枚ずつ続けて処理。処理済みの写真を処理し直すこともできます）
- 無制限の書き出し（無料では保存と共有を合わせて1日3回まで）

「すべて処理」を停止すると、処理中の1枚が終わってから止まります。書き出しは1枚ずつ行います。

商品IDは [ProStore.swift](ZaraZara/Pro/ProStore.swift) にあり、App Store Connectにも同じIDで登録します。価格と無料トライアルはApp Store Connectの設定が表示されます。[ZaraZara.storekit](ZaraZara.storekit) は開発用の設定で、Xcodeから起動したときだけ使われます。

## macOSアプリを使う

同じソースコードをmacOS 27.0以降向けのネイティブアプリとしてビルドできます。写真の読み込みはPhotosPicker、書き出しはファイルへの保存か共有シートで行います。

```sh
make build-macos   # macOS向けにビルド（Rustのスタティックライブラリをリンク）
make test-macos    # ローカルのmacOSでテストを実行
```

macOS向けのトリプルは `aarch64-apple-darwin` です。ライブラリが存在しない場合は先に `cargo build -p denoise-ffi --target aarch64-apple-darwin` を実行します。それ以外のライブラリ参照や操作の流れはiOSアプリと同じです。

### Lightroomから開いて編集する

macOSアプリは、Lightroom ClassicやLightroomの「他のアプリケーションで編集」の編集先に指定できます。Lightroom Classicでは、環境設定の「外部編集」にある「その他の外部エディター」でZaraZaraを選びます。クラウド版のLightroomでは、写真を編集に渡すときのアプリケーションの選択画面でZaraZaraを選びます。ファイル形式はTIFF（圧縮なし、16ビット）、カラースペースはsRGBにしてください。ZaraZaraはsRGBで処理するため、ProPhoto RGBなどで渡すと、sRGBで表せない鮮やかな色が失われます。

1. Lightroomで写真を選び、「他のアプリケーションで編集」からZaraZaraを選びます。写真はZaraZaraの編集画面で開きます。
2. 「ノイズを除去」を押します。
3. 「元のファイルに上書き」を押し、Lightroomに戻ります。クラウド版では、戻ったあとにLightroomの画面で「完了」を押すと、結果が元の写真とは別の1枚として追加されます。編集が見つからないと表示されたときは、上書きしたファイルか、「保存」で書き出したファイルを選びます。

上書きしても、ファイルの形式、ビット数、撮影情報やレーティングなどのメタデータは残ります。上書きできる形式はTIFF、PSD、JPEG、PNGです。レイヤーのあるTIFFとPSDは、レイヤーが失われるため上書きできません。上書きも1回の書き出しとして数えます。Finderの「このアプリケーションで開く」で開いた写真も、同じように上書きできます。

Lightroomが渡すのは現像後の画像なので、Pro RAW Denoiseと学習型ノンローカルは使えません。使う場合は、RAWファイルをZaraZaraに直接追加し、DNGで保存してからLightroomに読み込んでください。

## CLIを使う

Rust 1.88以降、C++コンパイラ、libclangが必要です。リポジトリのルートで実行します。

```sh
cargo run --release -p denoise -- input.jpg -o output.tiff
cargo run --release -p denoise -- input.ARW -o output.tiff
cargo run --release -p denoise -- input.png -o output.png --algorithm median
cargo run --release -p denoise -- input.jpg -o output.jpg --bit-depth 8
```

画像をまとめて処理する場合は、出力先のディレクトリを先に作成します。

```sh
mkdir output
cargo run --release -p denoise -- ./input -o ./output --algorithm bilateral
```

一括処理は直下の対応RAW・JPEG・PNG・TIFFを対象にします。出力は既定でTIFFです。`--output-format png` または `--output-format jpg --bit-depth 8` に変更できます。途中でエラーが起きた場合、それまでに作成したファイルは残ります。

出力先が既に存在する場合はエラーにし、元画像を上書きしません。処理中に書き出しが失敗した場合は、不完全な出力ファイルの削除を試みます。

## 設定

| オプション | 動作 |
| --- | --- |
| `--algorithm auto` / `bilateral` / `median` / `nlm` / `wavelet` / `bm3d` / `tv` | `auto` は現在 `bilateral` を選択 |
| `--config settings.json` | JSON設定ファイルを読み込む |
| `--luminance-strength 0.0..1.0` | 輝度の処理結果を元画像に混ぜる割合。全方式共通。既定は0.8 |
| `--chroma-strength 0.0..1.0` | 色差の処理結果を元画像に混ぜる割合。全方式共通。既定は0.9 |
| `--detail-preservation 0.0..1.0` | 細部を残す度合い。bilateral・NLMでは平均する画素の選び方、waveletでは閾値、BM3Dでは想定ノイズ量、TVでは平滑化の強さを変える。medianでは指定不可。既定は0.7 |
| `--noise-sigma 0.0..1.0` | bilateral、NLM、wavelet、BM3D、TVで使うノイズ標準偏差。各成分に同じ値を使用。省略時は画像から推定。medianでは指定不可 |
| `--raw-strength 0.0..1.0` | 実験的なRAW現像前フィルターの強さ |
| `--raw-noise-sigma 0.0..1.0` | RAWセンサー値のノイズ標準偏差を65535で割った値。省略時は画像から推定 |
| `--bit-depth 8` / `16` | 出力のチャンネルあたりビット深度。既定は16 |
| `--quiet` | 処理対象の表示を抑制。エラーは表示 |
| `--verbose` | 処理開始に加えて完了を表示 |
| `--log-format jsonl` | 処理ログと実行時エラーを標準エラーにJSON Lines形式で出力 |

JPEGは8ビットのみです。透明な画像をJPEGに変換する場合はエラーになります。その他のオプションは `cargo run -p denoise -- --help` で確認できます。

設定ファイルの例:

```json
{
  "algorithm": "nlm",
  "luminance_strength": 0.7,
  "chroma_strength": 0.9,
  "detail_preservation": 0.85,
  "noise_sigma": 0.05,
  "bit_depth": 16,
  "output_format": "tiff"
}
```

各項目は省略できます。優先順位はコマンドライン、JSON、既定値の順です。`output_format` はディレクトリの一括処理に使います。未知の項目はエラーになります。

RAW現像前のフィルターは、明示的に指定した場合だけ動作します。例えば次のように指定します。数値は例であり、カメラごとに適切な値を測定する必要があります。

```sh
cargo run --release -p denoise -- input.ARW -o output.tiff \
  --raw-strength 0.5 --raw-noise-sigma 0.005
```

このフィルターはBayerとX-Transの同じCFA位相の画素を比較します。黒レベルの補正とデモザイクはLibRawが行います。自動推定は同じCFA位相の画素間の差を使う簡易的な方法で、模様や明るさに左右されます。RAWとRGBのノイズ標準偏差は別の値です。非対応のCFAや黒レベルのパターンはエラーにします。

## 現在の制約

- RAW入力は通常、LibRawで現像して16ビットRGBに変換してからノイズ除去します。現像前のフィルターは実験段階です。HEIFとDNG出力には対応していません。
- RAWの対応可否はカメラと形式によって異なります。Sony a7 III、Canon EOS R、Nikon Z 6、Fujifilm X-T4、Ricoh GR IIIのサンプルで処理を確認しましたが、すべての機種・形式を検証したわけではありません。
- JPEG・PNG・TIFF入力では、色空間変換やICCプロファイルの適用を行いません。RAWはLibRawの現像設定で色変換されます。EXIFや撮影日時などのメタデータは出力に引き継がないため、元画像と見た目が異なる場合があります。
- 全方式とも画像を最大6段階に縮小し、粗い段階から順に処理します。輝度と色差のノイズ量は段階ごとに推定するため、高ISOで出る数ピクセル幅の色ムラも抑えられます。輝度は細かい3段階だけを処理します。
- bilateralは5×5の空間フィルターです。medianは5×5の中央値フィルターで、等倍では全画素を置き換えるため、細かな模様や星が失われる可能性があります。NLMは7×7の探索範囲で3×3のパッチを輝度と色差の両方で比較します。
- waveletは2×2のHaar変換とソフト閾値処理を、ブロック位置を4通りにずらして平均します。不透明な画像のみ処理します。
- BM3DはORNLの `bm3d_core` を通常の白色ノイズモードで使用し、輝度と2つの色差を別々に処理します。カラー画像専用の共同フィルタリングではありません。8×8以上の不透明な画像が必要で、最も時間がかかります。速度のため、基準ブロックは6画素間隔、探索は2画素刻みに間引いています。
- TVは輝度と各色差にRudin–Osher–Fatemiモデルを適用し、80回の反復で近似します。不透明な画像のみ処理します。細かなテクスチャの消失や階段状の不自然さが生じる可能性があります。
- 高ISOの色ムラを優先して調整しています。ノイズの少ない写真で細部が失われる場合は、strengthを下げるか `--detail-preservation` を上げてください。
- アプリのRAW現像にはAppleのデコーダーのversion 9を使います。version 8では高ISO写真の暗部が赤紫になるためです。非対応の機種と、必要なデータをダウンロードできない場合は以前のバージョンで現像します。version 9は現像の時点でもノイズを減らします。
- DnCNN・FFDNet・DRUNetはアプリ専用で、CLIでは使えません。MPSGraphを使いGPUで処理します。iOSシミュレーターでは動かず、エラーになります。不透明な画像のみ処理します。いずれも白色ノイズで学習したモデルのため、上記の段階処理と組み合わせています。
- DnCNNはノイズ量を自分で判断するため、strength以外の調整項目はありません。輝度にはグレースケール用、色差にはカラー用のモデルを使います。現像で隣の画素とつながったノイズは、画素を1つおきに抜き出した画像に分けて処理します。
- FFDNetは縦・横・斜めの成分から推定したノイズ量を使います。強いノイズでは細部も失われるため、必要に応じて `Detail preservation` を上げてください。
- DRUNetはFFDNetと同じ方法でノイズ量を決めます。モデルが大きく、2400万画素の写真ではFFDNetの約5倍の時間がかかりました。
- Pro RAW Denoiseはアプリ専用で、現像前のセンサーの値からノイズを取り除きます。結果をRAWファイルのコピーに書き戻し、処理前と同じAppleの現像処理に渡します。元のファイルは変更しません。ノイズ量は写真ごとに自動で推定します。`Detail preservation` は0.7で推定どおりのノイズ量を使い、上げると弱く、下げると強く処理します。
- アプリは、どの方式でもノイズ除去の最後に輪郭だけをくっきりさせます。強さは `Sharpness` で変えられ、既定は0.5、0で無効です。明るさごとに残ったノイズの量を測り、それより十分に強く、向きのそろった輪郭だけを処理します。輪郭はScharrフィルターとStructure Tensorで探し、輪郭を横切る向きのDifference of Gaussiansで強調します。失われた細部は戻りません。DNGでの書き出しとCLIには適用しません。
- アプリの `Edge protection`（輪郭保護、既定はオン）は、ノイズ除去で輪郭がぼけるのを抑えます。残ったノイズの量を推定し、Scharrフィルター（2段階の細かさ）とStructure Tensorで輪郭の強さ・方向・信頼度のマップを作り、除去で消えた分を輪郭に沿って平均して戻します。Pro RAW Denoiseと学習型ノンローカルでは、下書きのノイズ除去からマップを作り、本番の処理で輪郭に想定するノイズ量も9%減らします。正解のある合成画像では、bilateral・median・NLM・wavelet・TVで輪郭の誤差がはっきり減り、BM3D・DnCNN・FFDNet・DRUNetでは差がわずかでした。CLIでは使えません。
- Pro RAW Denoiseと学習型ノンローカルの結果はDNGで書き出せます。ノイズを除去したセンサーの値を保存するため、ほかのアプリでホワイトバランスや露出を調整できます。センサーの値は処理後に残していないので、書き出すときにもう一度処理します。輝度と色差の強さは現像前の値に適用し、現像も開いたアプリが行うため、アプリの表示とは少し変わります。macOSアプリではLibRawでDNGに変換します。iOSアプリでは、元の写真が非圧縮のDNGのときだけ使えます。
- X-TransのRAWとApple ProRAWなどのリニアDNGは、上の2方式を除く全方式の結果を、リニアDNG（全画素にRGBの値を持つDNG）で書き出せます。書き出すときに、現像前のリニアな値の平方根へ同じ設定でノイズ除去をかけ直すため、アプリの表示とは少し変わります。X-TransはLibRawでデモザイクします。リニアDNGは元のファイルに処理後の画像を加えるので、階調マップなどのタグが残りますが、埋め込みプレビューは処理前のままです。非圧縮のため、2600万画素で約160MBになります。iOSアプリで書き出せるのは、ProRAWなどのリニアDNGだけです。JPEG XLで圧縮したProRAWにも対応しますが、iPhoneで撮った実物では未確認です。iPhone 13 ProのProRAWを圧縮し直したファイルで、Appleの現像と結果が一致することを確認しました。Fujifilm X-T4・X-T30 II、iPhone 12 Pro・13 Proの写真で確認しました。
- 学習型ノンローカルもPro RAW Denoiseと同じ方法でRAWを処理します。似た部分を探してまとめて処理するネットワークで、Pro RAW Denoiseの約3倍の時間がかかりました。ノイズ量の推定にはPro RAW Denoiseのネットワークも使います。ほとんど真っ暗な写真では、輝点が残り、色が変わることがあります。
- Pro RAW Denoiseと学習型ノンローカルで使えるのは、非圧縮でベイヤー配列のRAW（ARW、DNGなどTIFF形式のもの）と、macOSアプリでの圧縮RAW（Canon CR3、Sonyの圧縮ARWなど）です。iOSアプリでの圧縮RAW、X-Trans、Apple ProRAWはエラーになります。実写ではSony a7 IIIの非圧縮ARW 2枚だけで確認しました。強いノイズの暗部には、筆跡のような細かい模様が残ることがあります。
- 圧縮RAWは、LibRawで非圧縮のDNGに変換してからPro RAW Denoiseと学習型ノンローカルで処理します。DNGはAppleの現像で元のRAWとわずかに色が変わるため、この2つの結果と比べる処理前の写真も、同じDNGから現像したものになります。変換したファイルは処理が終わると削除します。Canon EOS R5の高ISOのCR3と、Sony a7 IIIのISO 40000の圧縮ARWで確認しました。LibRaw 0.22.3を `vendor/rsraw-sys` に同梱しています。次の機種のサンプルで、変換したDNGの色が元のRAWと揃うことを確認しました: Canon EOS R5 Mark II・R6 Mark II・R8、Nikon Z 8・Z6 III・Z5 II・Zf、Sony a7 IV・a7R V、Fujifilm X-T5・X-T4、Panasonic GH6、Olympus E-M1 Mark III、OM SYSTEM OM-1、Leica Q3・SL3、Ricoh GR III、Sigma fp。ただし、明るさは機種によって変わり、Z5 IIでは暗くなります。元のDNGに埋め込まれたレンズ補正は引き継がないため、Leica Q3などでは歪みと周辺の暗さが残ります。ISO 100などノイズの少ない写真でも、ノイズ量を推定できずにエラーになることがあります。iOSアプリでは使えません。
- YONDの作者はノイズ推定（CNE）と変換（EM-VST）のソースコードを公開していないため、論文の数式から実装しました。作者の実装と結果が一致するかは確認していません。
- 自動推定は画像全体から最大262,144個の不透明な2×2領域を選びます。輝度と各色差のノイズは別々に推定します。テクスチャやJPEG圧縮による影響を受けるため、必要に応じて `--noise-sigma` を指定してください。手動指定した値は各成分に同じ値が使われます。
- 画像全体と中間バッファをメモリに保持します。タイル処理、進捗率、キャンセルは未実装です。引数解析エラーやLibRaw内部の診断はJSON Lines形式にならない場合があります。
- 現像前フィルターはSony a7 IIIとFujifilm X-T4の実写サンプルで動作を確認しましたが、画質の改善は未検証です。高ISO画像、画質・速度・メモリの比較も未検証です。写真の品質を保証するものではありません。

## テスト

```sh
cargo test --workspace -- --nocapture
cargo clippy --workspace --all-targets -- -D warnings
```

人工ノイズを加えた単一の平坦画像では、テストが処理前後のPSNRを表示します。これは実写画像やディテール保持の評価には代わりません。調査結果と今後の検証項目は [docs/research.md](docs/research.md) を参照してください。

同じサイズの基準画像と処理画像は、次のコマンドで比較できます。

```sh
cargo run --release -p denoise-bench -- reference.png denoised.tiff --noisy noisy.png
```

標準出力にJSONでMSE、PSNR、SSIM、輝度勾配のMSE（`gradient_mse`）、平均色差（`delta_e76_mean`）、指標の計算時間を表示します。`--noisy` を指定するとMSEの減少率も表示します。PSNRはRGB全体、SSIMと輝度勾配は輝度に対して計算します。輝度勾配のMSEは隣接画素の水平・垂直方向の輝度差を基準画像と比較し、失われたエッジと余分に生じたエッジの両方を誤差として扱います。小さいほど基準に近い値ですが、これだけでディテールの自然さは判定できません。隣接画素のない1×1画像では `null` です。平均色差は、画像をsRGBと仮定してD65のCIELABに変換し、各画素のCIE76色差を平均します。SSIMは11×11のガウス窓を使い、画像の端は端の画素を複製して扱います。同一画像のPSNRは無限大のためJSONでは `null` です。透明画素のある画像は比較できません。

色プロファイルの補正、画像の位置合わせ、MS-SSIM、LPIPS、DISTSには対応していません。基準画像と対象画像のサイズや色空間は、比較前にそろえてください。

Sony a7 IIIの実写サンプルを使うテストは、画像が大きいため通常のテストから除外しています。[CC0サンプル](https://github.com/tellodaniel/revelraw-sample-raw-files)の `Sony-a7III.ARW` を用意し、次のように実行できます。

```sh
ZARAZARA_RAW_FIXTURE=/path/to/Sony-a7III.ARW cargo test --release -p denoise --test cli sony_arw_is_denoised_to_16_bit_tiff -- --ignored
```

RAW処理には、MITライセンスのrsrawと、それに同梱されるLibRawを使用します。LibRawはLGPL 2.1またはCDDL 1.0の条件を選択でき、配布時には選択したライセンスへの対応が必要です。macOSアプリにも含まれ、CDDL 1.0を選択しています。

DnCNNとFFDNetの学習済み重みは、MITライセンスの [KAIR](https://github.com/cszn/KAIR) が配布する `dncnn_color_blind`、`dncnn_gray_blind`、`ffdnet_color` を `tools/convert_kair_weights.py` で変換したものです。ライセンスは [KAIR-LICENSE.txt](ZaraZara/Models/KAIR-LICENSE.txt) にあります。

YONDの学習済み重みは、MITライセンスの [YOND](https://github.com/fenghansen/YOND_public) の作者が [Hugging Face](https://huggingface.co/spaces/hansen97/YOND) で配布する `Gaussian_GRU_mix_5to50_norm_noclip_last_model.pth` を、`tools/convert_kair_weights.py --half` で変換したものです。ライセンスは [YOND-LICENSE.txt](ZaraZara/Models/YOND-LICENSE.txt) にあります。

DRUNetの学習済み重みは、同じくKAIRが配布する `drunet_color` です。学習型ノンローカルの重みは、MITライセンスの [nonlocal-matchfilter](https://github.com/MIA-UIB/nonlocal-matchfilter) が配布する `rawnoise_25_15_9nbr` です。どちらも同じスクリプトの `--half` で変換しました。後者のライセンスは [NONLOCAL-LICENSE.txt](ZaraZara/Models/NONLOCAL-LICENSE.txt) にあります。

BM3DにはMITライセンスの [bm3d_core](https://github.com/ornlneutronimaging/bm3dornl) を使用します。配布時はライセンス表示が必要です。
