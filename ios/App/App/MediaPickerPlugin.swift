import Foundation
import UIKit
import Capacitor
import PhotosUI
import UniformTypeIdentifiers

/// 写真ライブラリのみを表示するファイル選択プラグイン。
/// PHPickerViewController を使うため「ビデオを撮る／写真を撮る」は表示されず、
/// 写真ライブラリへのアクセス許可も不要。
///
/// 選択確定後、ファイルのコピー（iCloud からのダウンロードを含む）が終わるまで
/// JS 側の Promise は返らない。その待ち時間が無反応に見えないよう、
/// 選択が確定した瞬間にネイティブ側で「読み込み中…」オーバーレイを即表示し、
/// JS 側の表示に引き継いだら `hideLoading` で消す。
@objc(MediaPickerPlugin)
public class MediaPickerPlugin: CAPPlugin, CAPBridgedPlugin {
    public let identifier = "MediaPickerPlugin"
    public let jsName = "MediaPicker"
    public let pluginMethods: [CAPPluginMethod] = [
        CAPPluginMethod(name: "pick", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "hideLoading", returnType: CAPPluginReturnPromise)
    ]

    private var savedCall: CAPPluginCall?
    private var pickingVideo = true

    // 読み込み中オーバーレイ（メインスレッドでのみ触る）
    private var loadingOverlay: UIView?
    private var progressBar: UIView?
    private var progressFill: UIView?
    private var progressFillWidth: NSLayoutConstraint?
    private var progressFillLeading: NSLayoutConstraint?
    private var progressLabel: UILabel?
    private var progressDeterminate = false
    private var loadProgresses: [Progress] = []
    private var progressTimer: Timer?
    private var loadingGeneration = 0

    @objc func pick(_ call: CAPPluginCall) {
        if savedCall != nil {
            call.reject("すでに選択画面を開いています")
            return
        }
        let type = call.getString("type") ?? "video"
        let limit = call.getInt("limit") ?? 0
        pickingVideo = (type == "video")
        savedCall = call

        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            var config = PHPickerConfiguration()
            config.filter = self.pickingVideo ? .videos : .images
            config.selectionLimit = limit
            if #available(iOS 15.0, *) {
                config.selection = .ordered
            }
            let picker = PHPickerViewController(configuration: config)
            picker.delegate = self
            guard let presenter = self.bridge?.viewController else {
                self.savedCall?.reject("選択画面を表示できませんでした")
                self.savedCall = nil
                return
            }
            presenter.present(picker, animated: true, completion: nil)
        }
    }

    /// JS 側の読み込み表示に引き継いだら呼ばれる。
    @objc func hideLoading(_ call: CAPPluginCall) {
        DispatchQueue.main.async { [weak self] in
            self?.removeLoadingOverlay()
            call.resolve()
        }
    }

    // MARK: - 読み込み中オーバーレイ

    /// 選択確定の瞬間に呼ぶ。ピッカーが閉じるアニメーションの下に置くので、
    /// 閉じ終わる前から読み込み画面が見える。キャンセル時は呼ばない。
    /// 見た目は JS 側の読み込み画面（解析画面と揃えた形）と合わせてあり、
    /// 引き継ぎで大きく跳ねない。
    private func showLoadingOverlay(count: Int, isVideo: Bool) {
        removeLoadingOverlay()
        guard let presenter = bridge?.viewController else { return }

        func color(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat) -> UIColor {
            return UIColor(red: r / 255.0, green: g / 255.0, blue: b / 255.0, alpha: 1.0)
        }
        let ink = color(44, 58, 51)
        let sub = color(125, 122, 102)
        let tealDeep = color(7, 158, 151)
        let tealDark = color(6, 127, 122)
        let line = color(234, 223, 198)

        func roundedFont(_ size: CGFloat, _ weight: UIFont.Weight) -> UIFont {
            let base = UIFont.systemFont(ofSize: size, weight: weight)
            if let descriptor = base.fontDescriptor.withDesign(.rounded) {
                return UIFont(descriptor: descriptor, size: size)
            }
            return base
        }

        let overlay = UIView(frame: presenter.view.bounds)
        overlay.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        overlay.backgroundColor = color(253, 246, 231)
        overlay.isAccessibilityElement = true
        overlay.accessibilityLabel = "読み込み中"

        // サボらん（指差し）。アセットが無ければ出さない
        let imageView = UIImageView(image: UIImage(named: "SaboranLoading"))
        imageView.contentMode = .scaleAspectFit
        imageView.isHidden = imageView.image == nil
        if imageView.image != nil {
            imageView.heightAnchor.constraint(equalToConstant: 88).isActive = true
        }

        let title = UILabel()
        title.text = isVideo ? "動画を読み込んでるよ…" : "写真を読み込んでるよ…"
        title.font = roundedFont(19, .heavy)
        title.textColor = ink
        title.textAlignment = .center

        let subLabel = UILabel()
        if count > 1 {
            subLabel.text = isVideo ? "\(count)本の動画を読み込んでいます" : "\(count)枚の写真を読み込んでいます"
        } else {
            subLabel.text = "端末の中だけで処理してるよ。"
        }
        subLabel.font = UIFont.systemFont(ofSize: 13, weight: .bold)
        subLabel.textColor = sub
        subLabel.textAlignment = .center

        // 進捗バー（解析画面の .prog と同じ形）。進捗が取れるまでは
        // 38% 幅のフィルが左右に動く表示にする
        let bar = UIView()
        bar.backgroundColor = color(238, 229, 207)
        bar.layer.cornerRadius = 7
        bar.clipsToBounds = true
        bar.heightAnchor.constraint(equalToConstant: 14).isActive = true

        let fill = UIView()
        fill.backgroundColor = tealDeep
        fill.layer.cornerRadius = 7
        fill.translatesAutoresizingMaskIntoConstraints = false
        bar.addSubview(fill)
        let fillLeading = fill.leadingAnchor.constraint(equalTo: bar.leadingAnchor)
        let fillWidth = fill.widthAnchor.constraint(equalTo: bar.widthAnchor, multiplier: 0.38)
        NSLayoutConstraint.activate([
            fill.topAnchor.constraint(equalTo: bar.topAnchor),
            fill.bottomAnchor.constraint(equalTo: bar.bottomAnchor),
            fillLeading,
            fillWidth
        ])

        let countLabel = UILabel()
        countLabel.text = "読み込み中"
        countLabel.font = UIFont.systemFont(ofSize: 13.5, weight: .heavy)
        countLabel.textColor = sub

        let percent = UILabel()
        percent.text = "…"
        percent.font = UIFont.systemFont(ofSize: 17, weight: .heavy)
        percent.textColor = tealDark
        percent.textAlignment = .right

        let nums = UIStackView(arrangedSubviews: [countLabel, percent])
        nums.axis = .horizontal
        nums.alignment = .center
        nums.distribution = .fill

        // バナー広告モックカード（解析画面の「サボらんからのお知らせ」形式）
        let adCard = UIView()
        adCard.backgroundColor = color(255, 253, 247)
        adCard.layer.borderColor = line.cgColor
        adCard.layer.borderWidth = 1.5
        adCard.layer.cornerRadius = 19
        adCard.layer.shadowColor = tealDeep.cgColor
        adCard.layer.shadowOpacity = 0.12
        adCard.layer.shadowRadius = 15
        adCard.layer.shadowOffset = CGSize(width: 0, height: 10)

        let adLabel = UILabel()
        adLabel.text = " 広告 "
        adLabel.font = UIFont.systemFont(ofSize: 11, weight: .heavy)
        adLabel.textColor = sub
        adLabel.textAlignment = .center
        adLabel.layer.borderColor = line.cgColor
        adLabel.layer.borderWidth = 1
        adLabel.layer.cornerRadius = 11
        adLabel.clipsToBounds = true
        adLabel.heightAnchor.constraint(equalToConstant: 22).isActive = true
        adLabel.setContentHuggingPriority(.required, for: .horizontal)

        let adTitle = UILabel()
        adTitle.text = "サボらんからのお知らせ"
        adTitle.font = roundedFont(15, .heavy)
        adTitle.textColor = ink

        let adSub = UILabel()
        adSub.text = "ここに広告が入ります"
        adSub.font = UIFont.systemFont(ofSize: 12, weight: .bold)
        adSub.textColor = sub

        let adText = UIStackView(arrangedSubviews: [adTitle, adSub])
        adText.axis = .vertical
        adText.spacing = 2

        let adStatus = UILabel()
        adStatus.text = "広告再生中…"
        adStatus.font = UIFont.systemFont(ofSize: 13, weight: .heavy)
        adStatus.textColor = tealDark
        adStatus.setContentHuggingPriority(.required, for: .horizontal)

        let adRow = UIStackView(arrangedSubviews: [adLabel, adText, adStatus])
        adRow.axis = .horizontal
        adRow.alignment = .center
        adRow.spacing = 12
        adRow.translatesAutoresizingMaskIntoConstraints = false
        adCard.addSubview(adRow)
        NSLayoutConstraint.activate([
            adRow.topAnchor.constraint(equalTo: adCard.topAnchor, constant: 12),
            adRow.bottomAnchor.constraint(equalTo: adCard.bottomAnchor, constant: -12),
            adRow.leadingAnchor.constraint(equalTo: adCard.leadingAnchor, constant: 15),
            adRow.trailingAnchor.constraint(equalTo: adCard.trailingAnchor, constant: -15)
        ])

        let stack = UIStackView(arrangedSubviews: [imageView, title, subLabel, bar, nums, adCard])
        stack.axis = .vertical
        stack.alignment = .fill
        stack.spacing = 0
        stack.setCustomSpacing(10, after: imageView)
        stack.setCustomSpacing(4, after: title)
        stack.setCustomSpacing(20, after: subLabel)
        stack.setCustomSpacing(8, after: bar)
        stack.setCustomSpacing(48, after: nums)
        stack.translatesAutoresizingMaskIntoConstraints = false
        overlay.addSubview(stack)

        let stackWidth = stack.widthAnchor.constraint(equalTo: overlay.widthAnchor, constant: -40)
        stackWidth.priority = UILayoutPriority(999)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: overlay.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: overlay.safeAreaLayoutGuide.centerYAnchor),
            stack.widthAnchor.constraint(lessThanOrEqualToConstant: 420),
            stackWidth,
            stack.topAnchor.constraint(greaterThanOrEqualTo: overlay.safeAreaLayoutGuide.topAnchor, constant: 24),
            stack.bottomAnchor.constraint(lessThanOrEqualTo: overlay.safeAreaLayoutGuide.bottomAnchor, constant: -24)
        ])

        presenter.view.addSubview(overlay)
        presenter.view.bringSubviewToFront(overlay)
        overlay.layoutIfNeeded()

        loadingOverlay = overlay
        progressBar = bar
        progressFill = fill
        progressFillWidth = fillWidth
        progressFillLeading = fillLeading
        progressLabel = percent
        progressDeterminate = false
        loadProgresses = []
        loadingGeneration += 1

        // 進捗が取れるまでの「動いてる」表示
        let travel = bar.bounds.width * 0.62
        if travel > 0 {
            UIView.animate(withDuration: 1.0, delay: 0,
                           options: [.repeat, .autoreverse, .curveEaseInOut],
                           animations: {
                               fillLeading.constant = travel
                               overlay.layoutIfNeeded()
                           }, completion: nil)
        }

        let timer = Timer(timeInterval: 0.2, repeats: true) { [weak self] _ in
            self?.updateProgress()
        }
        RunLoop.main.add(timer, forMode: .common)
        progressTimer = timer
    }

    private func updateProgress() {
        guard loadingOverlay != nil else { return }
        let progresses = loadProgresses
        if progresses.isEmpty { return }
        var total = 0.0
        for progress in progresses {
            total += min(max(progress.fractionCompleted, 0.0), 1.0)
        }
        let average = total / Double(progresses.count)
        // 進捗が取れない（ローカルファイル等）間は動くバーのまま
        guard average > 0.01, let bar = progressBar, let fill = progressFill else { return }
        if !progressDeterminate {
            progressDeterminate = true
            fill.layer.removeAllAnimations()
            progressFillLeading?.constant = 0
        }
        progressFillWidth?.isActive = false
        let width = fill.widthAnchor.constraint(equalTo: bar.widthAnchor, multiplier: CGFloat(average))
        width.isActive = true
        progressFillWidth = width
        progressLabel?.text = "\(Int((average * 100).rounded()))%"
        UIView.animate(withDuration: 0.2) { [weak self] in
            self?.loadingOverlay?.layoutIfNeeded()
        }
    }

    private func removeLoadingOverlay() {
        progressTimer?.invalidate()
        progressTimer = nil
        loadProgresses = []
        progressFill?.layer.removeAllAnimations()
        loadingOverlay?.removeFromSuperview()
        loadingOverlay = nil
        progressBar = nil
        progressFill = nil
        progressFillWidth = nil
        progressFillLeading = nil
        progressLabel = nil
        progressDeterminate = false
    }

    /// JS が `hideLoading` を呼び損ねても画面が固まらないよう、数秒で自動的に消す。
    /// （通常は JS 側表示が出た直後に `hideLoading` で消える）
    private func scheduleFailsafeHide() {
        let generation = loadingGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
            guard let self = self else { return }
            if self.loadingGeneration == generation {
                self.removeLoadingOverlay()
            }
        }
    }
}

extension MediaPickerPlugin: PHPickerViewControllerDelegate {
    public func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
        // コピーを待たず、選択が確定したこの瞬間に表示する（キャンセル時は出さない）
        if !results.isEmpty {
            showLoadingOverlay(count: results.count, isVideo: pickingVideo)
        }
        picker.dismiss(animated: true, completion: nil)
        guard let call = savedCall else {
            removeLoadingOverlay()
            return
        }
        savedCall = nil

        if results.isEmpty {
            // キャンセル
            call.resolve(["files": [Any]()])
            return
        }

        let isVideo = pickingVideo
        let baseType: UTType = isVideo ? .movie : .image
        let sessionDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("MediaPicker", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: sessionDir, withIntermediateDirectories: true, attributes: nil)
        // 前回までのコピー残りを掃除する（今回のセッション以外だけ。溜まると容量不足で読み込めなくなる）
        let pickerRoot = sessionDir.deletingLastPathComponent()
        let currentName = sessionDir.lastPathComponent
        DispatchQueue.global(qos: .utility).async {
            let entries = (try? FileManager.default.contentsOfDirectory(at: pickerRoot, includingPropertiesForKeys: nil)) ?? []
            for entry in entries where entry.lastPathComponent != currentName {
                try? FileManager.default.removeItem(at: entry)
            }
        }

        var collected: [Int: [String: String]] = [:]
        let lock = NSLock()
        let group = DispatchGroup()

        for (index, result) in results.enumerated() {
            let provider = result.itemProvider
            let typeId = provider.registeredTypeIdentifiers.first(where: { UTType($0)?.conforms(to: baseType) ?? false })
                ?? baseType.identifier
            group.enter()
            let progress = provider.loadFileRepresentation(forTypeIdentifier: typeId) { url, _ in
                defer { group.leave() }
                guard let url = url else { return }

                var name = provider.suggestedName ?? url.lastPathComponent
                name = (name as NSString).lastPathComponent
                if name.isEmpty {
                    name = "file"
                }
                if (name as NSString).pathExtension.isEmpty {
                    let ext = UTType(typeId)?.preferredFilenameExtension ?? (isVideo ? "mov" : "jpg")
                    name += "." + ext
                }
                let dest = sessionDir.appendingPathComponent("\(index)-\(name)")
                do {
                    // url はこのクロージャを抜けると消えるので、ここでコピーする
                    try FileManager.default.copyItem(at: url, to: dest)
                } catch {
                    return
                }
                let mime = UTType(typeId)?.preferredMIMEType
                    ?? UTType(filenameExtension: dest.pathExtension)?.preferredMIMEType
                    ?? (isVideo ? "video/quicktime" : "image/jpeg")
                lock.lock()
                collected[index] = ["path": dest.path, "name": name, "mime": mime]
                lock.unlock()
            }
            // iCloud からのダウンロード進捗をオーバーレイのバーに反映する
            loadProgresses.append(progress)
        }

        group.notify(queue: .main) { [weak self] in
            let files = collected.keys.sorted().compactMap { collected[$0] }
            if files.isEmpty {
                self?.removeLoadingOverlay()
                call.reject("ファイルを読み込めませんでした")
            } else {
                // JS 側表示への引き継ぎを待つ（呼ばれなければ数秒で自動消去）
                self?.scheduleFailsafeHide()
                call.resolve(["files": files])
            }
        }
    }
}
