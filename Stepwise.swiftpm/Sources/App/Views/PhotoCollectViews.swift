import SwiftUI
import PhotosUI
#if os(iOS)
import VisionKit
#endif

/// “拍照收集错题”的按钮：有相机时点开是“拍照 / 从相册选择”两项，没有相机（模拟器）时直接从相册选。
/// 收藏的中间栏、空状态、收藏页右上角都用它；真正打开扫描和相册的是最外层的 PhotoCollectHost
struct PhotoCollectMenu<Content: View>: View {
    @EnvironmentObject var store: AppStore
    @ViewBuilder var label: () -> Content

    var body: some View {
        Group {
            if Self.canScan {
                Menu {
                    Button { store.requestPhotoCollect(.scan) } label: { Label("拍照", systemImage: "camera") }
                    Button { store.requestPhotoCollect(.album) } label: { Label("从相册选择", systemImage: "photo.on.rectangle") }
                } label: {
                    label()
                }
            } else {
                Button { store.requestPhotoCollect(.album) } label: { label() }
            }
        }
        .disabled(store.photoCollectStartedAt != nil)
    }

    private static var canScan: Bool {
        #if os(iOS)
        VNDocumentCameraViewController.isSupported
        #else
        false
        #endif
    }
}

/// 收藏中间栏最上面的一行：平时是“拍照收集错题”按钮，识别时是进度（可以取消），没识别成功时可以重试
struct PhotoCollectRow: View {
    @EnvironmentObject var store: AppStore
    /// 收藏还是空的：按钮在中间的说明里，这里平时不再放一个
    let showsButton: Bool

    var body: some View {
        if store.photoCollectStartedAt != nil {
            PhotoCollectProgressRow(progress: store.photoCollectProgress) { store.stopPhotoCollect() }
        } else if let failed = store.photoCollectFailed {
            VStack(alignment: .leading, spacing: 8) {
                Label("\(failed.count) 张照片没有识别成功", systemImage: "exclamationmark.triangle")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                HStack(spacing: 10) {
                    Button("重试") { store.retryPhotoCollect() }
                        .buttonStyle(.borderedProminent)
                    Button("不要了") { store.photoCollectFailed = nil }
                        .buttonStyle(.bordered)
                }
                .controlSize(.small)
            }
            .padding(.vertical, 4)
        } else if showsButton {
            PhotoCollectMenu {
                Label("拍照收集错题", systemImage: "camera.viewfinder")
                    .font(.subheadline.weight(.medium))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 3)
            }
            .buttonStyle(.bordered)
        }
    }
}

private struct PhotoCollectProgressRow: View {
    @ObservedObject var progress: PhotoCollectProgress
    let stop: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("正在识别题目…").font(.subheadline.weight(.medium))
                Spacer()
                Button("取消", action: stop)
                    .font(.subheadline)
                    .buttonStyle(.borderless)
            }
            GenerationProgressView(progress: progress.value, parallel: true) { String(localized: "已识别 \($0) 道题") }
        }
        .padding(.vertical, 4)
    }
}

/// 打开文档扫描 / 相册，拿到照片交给 store 识别。挂在最外层：屏幕窄、中间栏收着，或者只露着中间栏的时候都在
struct PhotoCollectHost: ViewModifier {
    @EnvironmentObject var store: AppStore
    @State private var photoItems: [PhotosPickerItem] = []

    func body(content: Content) -> some View {
        content
            #if os(iOS)
            .fullScreenCover(isPresented: showing(.scan)) {
                DocumentScanner { images in
                    store.photoCollectSource = nil
                    if !images.isEmpty { store.collectPhotos { images } }
                }
                .ignoresSafeArea()
            }
            #endif
            .photosPicker(isPresented: showing(.album), selection: $photoItems, maxSelectionCount: 6, matching: .images)
            .onChange(of: photoItems) { loadPhotos() }
    }

    private func showing(_ source: PhotoCollectSource) -> Binding<Bool> {
        Binding(get: { store.photoCollectSource == source },
                set: { if !$0, store.photoCollectSource == source { store.photoCollectSource = nil } })
    }

    private func loadPhotos() {
        let items = photoItems
        guard !items.isEmpty else { return }
        photoItems = []
        store.collectPhotos {
            var images: [Data] = []
            for item in items {
                if let data = try? await item.loadTransferable(type: Data.self),
                   let jpeg = await Task.detached(priority: .userInitiated, operation: { ImageUtil.normalizedJPEG(data) }).value {
                    images.append(jpeg)
                }
            }
            return images
        }
    }
}
