# 画像処理方式の調査

Rustの共通エンジンに組み込む候補を調べた。現時点ではLibRawによるRAW現像、実験的なRAW現像前フィルター、RGB領域のbilateral・median・NLM・Haar wavelet・BM3D・Total Variationを実装している。実写ノイズでの品質、メモリ、速度はこのリポジトリでは比較していない。

## RAW入力

[LibRaw](https://github.com/LibRaw/LibRaw) はRAW画素、CFA、ブラックレベル、ホワイトバランスなどの取得に対応する。ライセンスはLGPL 2.1またはCDDL 1.0から選べる。再配布方法とiOSでのリンク条件は確認が必要である。LibRaw自身は付属のRAW現像処理を製品品質のレンダリングとは位置づけていない。

[rawloader](https://docs.rs/crate/rawloader/latest) はRustからRAW画素とメタデータを取得でき、Sony ARW、Nikon NEF、Fujifilm RAFなどを対応形式として挙げている。対応カメラやCR3への対応は別途確認する必要がある。現実装ではLibRawを使い、Sony a7 III、Canon EOS R、Nikon Z 6、Fujifilm X-T4、Ricoh GR IIIの各サンプルで現像後のRGB処理を確認した。RAW現像前のフィルターはSony a7 IIIとFujifilm X-T4のサンプルで動作を確認したが、画質は評価していない。

RAW領域で処理する場合は、ブラック・ホワイトレベル、CFA配列、クロップ、ホワイトバランス、カメラ色空間を扱う必要がある。BayerとX-Transを区別し、デモザイク後のRGB処理と混同しない設計が必要である。

## BM3DとAI

[Tampere UniversityのBM3D / BM4D配布ページ](https://webpages.tuni.fi/foi/GCF-BM3D/) は、提供ソフトウェアを非営利の教育・研究用途に限定している。その実装は商用利用を前提とした本体には組み込まない。商用利用を認める別実装を採用する場合も、そのコードと依存物の条件を個別に確認する。

[ORNLのbm3d_core](https://github.com/ornlneutronimaging/bm3dornl) はMITライセンスで公開され、白色ノイズ向けの通常BM3Dを提供する。バージョン0.15.0をRGB変換後の各成分に適用している。もとは科学画像を対象とした実装で、実写ノイズや高ISO画像での画質と性能は未評価である。配布時は依存物を含めてライセンス条件を確認する。

試行として、JPEG写真の中央128×128画素に標準偏差0.035の人工ノイズを加えた。Balancedプリセットで比較すると、PSNRはbilateralが35.12 dB、waveletが31.62 dB、BM3Dが32.32 dBだった。これは1画像・1条件の結果であり、実写ノイズや高ISOでの優劣は判断できない。

[YOND](https://arxiv.org/abs/2506.03645) は、RAWのノイズを1枚の写真から推定し、分散が一定になるよう変換してから、合成ノイズだけで学習したU-Netで処理する。[公開コード](https://github.com/fenghansen/YOND_public) と重みはMITライセンスだが、ノイズ推定と変換は難読化されている。アプリには重みだけを使い、残りは論文の数式から実装した。ISO 102400のSony a7 IIIの写真で効果を目視で確認したが、公開データセットでの評価はしていない。

[Learned Nonlocal Feature Matching and Filtering](https://arxiv.org/abs/2604.17453) は、画素ごとのノイズ量を入力し、似た特徴を集めて処理するRAW用のネットワークである。コードと重みはMITライセンスで、CUDA専用の処理をMPSGraphに置き換えてアプリに組み込んだ。ISO 102400の写真ではYONDに近い結果だが、ほとんど真っ暗な写真では輝点と色の変化が残った。

[Noise2Noise](https://github.com/NVlabs/noise2noise) はノイズのある写真同士で学習する方法で、公式のコードは非商用のCC BY-NC 4.0である。そのため組み込んでいない。

[NAFNet](https://github.com/megvii-research/NAFNet/blob/main/LICENSE) のリポジトリはMITライセンスとBasicSR由来部分のApache 2.0を記載している。[Restormer](https://github.com/swz30/Restormer/blob/main/LICENSE.md) のリポジトリはMITライセンスを記載している。いずれもモデルの重み、学習データ、変換後の配布条件を別途確認する必要がある。モデルの品質、推論速度、メモリ、RAW対応は未評価である。

[LibreYOLOが再配布するNAFNet重み](https://huggingface.co/LibreYOLO/LibreNAFNetl-restore-sidd) は、モデルカードでMITライセンスを明記している。[ONNX形式の別の圧縮モデル](https://huggingface.co/GavGuile/smolanything-nafnet-denoise) もMITとされるが、モデルカードには一部の暗く平坦な画像で無関係な色や模様が生じたとの報告がある。いずれも本アプリには組み込んでおらず、実写RAWや超高ISOでの性能は未確認である。

## ノイズ推定とApple向け処理

Total Variationは [Rudin–Osher–Fatemiモデルを主双対法で解く方式](https://metricgate.com/docs/chambolle-pock-tv-image/) を用いる。輝度と色差ごとに80回反復し、ノイズ推定値と設定値を正則化の重みに反映する。反復回数は固定で、収束や実写画像での画質は確認していない。

[HaarウェーブレットとMADを用いたノイズ推定の研究](https://pmc.ncbi.nlm.nih.gov/articles/PMC6359535/) は、均一な領域を選び局所ノイズを推定している。現在のRGB側の実装は、不透明な2×2画素のブロックを画像全体から最大262,144個選んでノイズを推定する。wavelet・BM3D・TVでは輝度と2つの色差を別々に推定するが、局所的な変化は考慮しない。RAW側の推定も、画像全体から選んだ同一CFA位相の画素ペアを使用する。選択はいずれも再現可能だが、画像の質感や圧縮、クリッピングの影響を受ける。この論文の手法は再現していない。RAWの信号依存ノイズ（Poisson-Gaussianモデル）は、アプリのYONDと学習型ノンローカルだけが考慮する。

[CIRAWFilter](https://developer.apple.com/documentation/coreimage/cirawfilter) はAppleプラットフォームでRAW画像を処理する選択肢となる。ただし、独立したRAWセンサー画素へのアクセスやRustエンジンとの一致は、この調査では確認していない。[Metal Performance Shaders](https://developer.apple.com/documentation/metalperformanceshaders) やCore MLを使う場合は、転送を含めた処理時間とメモリをCPU版と実測比較する必要がある。

## 残る検証

実際のカメラのRAW・JPEGと正解画像を含むデータセットを用意し、PSNRだけでなくSSIM、色差、エッジ・テクスチャ保持も評価する必要がある。ISO 409600を含む高ISO画像、星空、肌、毛、草木、圧縮画像も対象にする。現状の合成画像テストは、その代替にはならない。
