import SwiftUI
import Translation
import UIKit
import PDFKit

/// 阅读页:PDF 渲染 + 取词 + 选页 + 阅读位置记忆。
struct ReaderView: View {
    let doc: DocumentRecord
    let store: DocumentStore
    @Environment(\.openWindow) private var openWindow
    @Environment(\.supportsMultipleWindows) private var supportsMultipleWindows

    @State private var pdfLoadFailed = false
    @State private var inkSaveFailed = false
    @State private var pdfLoadAttempt = 0
    @State private var currentPage: Int
    @State private var resolvedURL: URL?
    @State private var optimizing = false
    @State private var translationRequest: SentenceTranslationRequest?
    @State private var currentSelectionInfo: SelectionInfo?
    @State private var showPageJump = false
    @State private var cardContent: ReaderCardContent?
    @State private var readerHandle = ReaderHandle()
    @State private var saveTask: Task<Void, Never>?
    @State private var showSettings = false
    @State private var showToolCustomization = false
    @State private var showVocab = false
    @State private var suppressSave = false
    @AppStorage("autoSpeakOnSelect") private var autoSpeakOnSelect = false
    @AppStorage(FeatureFlags.contextReadingEnabledKey) private var contextReadingEnabled = false
    @AppStorage(TranslationModel.preferenceKey) private var translationModelID = TranslationModel.systemID
    @AppStorage(TranslationModel.labBackendKey) private var translationBackend = TranslationModel.Backend.metal
    @State private var translationPrefetch: Task<Void, Never>?
    @State private var contextReadingGeneration = 0
    @State private var contextOCRPage: ContextOCRPage?
    @State private var activeContextOCRRunID: UUID?
    @State private var pendingOCRCharacterRefinement: PendingOCRCharacterRefinement?
    @State private var activeDocumentOCRRunID: UUID?
    /// v0.9.0(M4):标记 / 阅读模式(工具栏铅笔按钮或 Pencil Pro 挤压切换;持久记忆)
    /// v0.24.0:改成**按书记忆**(pencil.doc.<sha>.mark),回主页不再强制退出书写 ——
    /// 用户反馈"用过的工具回到主界面再进来就被重置了"。设置里可关掉"恢复上次书写状态"。
    @State private var markMode = false
    @State private var formulaCircleActive = false
    @State private var formulaCircleMessage: String?
    /// v0.11.0(M4-B):Pencil 悬停预览 / 触觉开关
    @AppStorage("pencilHoverPreview") private var pencilHoverPreview = true
    @AppStorage("pencilHaptics") private var pencilHaptics = true
    /// v0.11.0(M4-B):悬停预览(迷你释义气泡)
    @StateObject private var wordInteraction = WordInteractionSession()
    /// v0.11.0(M6):扫描版 OCR 进度
    @State private var ocrRunning = false
    @State private var ocrDone = 0
    @State private var ocrTotal = 0
    /// v0.12.0(M7):夜间模式 / 目录书签 / 全文搜索 / 词频分析 / 批注版导出
    @AppStorage("readerNightMode") private var nightMode = false
    @State private var showOutline = false
    @State private var showSearch = false
    @State private var showAnalyze = false
    @State private var exportProgress: String?
    @State private var exportFailed = false
    @State private var shareFile: ShareFileItem?
    @Environment(\.scenePhase) private var scenePhase
    /// 生词本"一键抵达"目标(v0.8.0;来自主页生词本=预览模式,会话内不记忆阅读位置)
    let jumpTarget: VocabJumpTarget?

    /// v0.14.0:手写工具会话(浮动工具带)
    @StateObject private var pencilTools = PencilToolSession()
    /// v0.15.0:挤压弧形工具盘锚点(nil = 收起)
    @State private var arcAnchor: CGPoint?
    @State private var showGraph = false
    @State private var capturing = false
    @State private var inkUndoRevision = 0
    @State private var captureMessage: String?
    @State private var captureThumbnail: UIImage?
    @State private var lastCaptureId: String?
    @StateObject private var graphModel: KnowledgeGraphStore
    /// v0.23.0:页面缩略图 / 双页显示 / 清空本页手写
    @State private var showThumbnails = false
    @State private var confirmClearInk = false
    /// v0.23.2:页面排布(纵向连续 / 横向连续 / 双页并排)
    @AppStorage("readerLayoutMode") private var layoutMode = "vertical"
    /// v0.24.0:工具条自由位置(归一化比例换算成当前容器里的偏移)+ 拖动状态
    @State private var dockOffset: CGSize = .zero
    @State private var dockDragOrigin: CGSize?
    @State private var dockDragActive = false
    @State private var dockSize: CGSize = .zero
    @State private var dockBounds: CGSize = .zero
    @State private var readerTopOverlayGlobalMaxY: CGFloat?
    /// v0.16.0:Notability 式专注模式 —— 只留纸面与退出按钮,隐藏顶栏与阅读动作条。
    @State private var focusMode = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.readerPanelClose) private var panelClose
    @Environment(\.dismiss) private var dismiss
    private func closePanel() { if let panelClose { panelClose() } else { dismiss() } }

    init(doc: DocumentRecord, store: DocumentStore, jumpTarget: VocabJumpTarget? = nil) {
        self.doc = doc
        self.store = store
        self.jumpTarget = jumpTarget
        _graphModel = StateObject(wrappedValue: KnowledgeGraphStore.session(docId: doc.sha256, db: store.db))
        _currentPage = State(initialValue: jumpTarget?.page ?? doc.lastPage)
        _suppressSave = State(initialValue: jumpTarget != nil)
        // v0.24.0:按书恢复上次的书写状态(可在设置里关闭)
        let restoreWriting = (UserDefaults.standard.object(forKey: "restoreWritingState") as? Bool) ?? true
        let savedMark = (UserDefaults.standard.object(forKey: "pencil.doc.\(doc.sha256).mark") as? Bool) ?? false
        _markMode = State(initialValue: restoreWriting && savedMark)
    }

    var body: some View {
        lifecycleContent
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("reader.document")
    }

    // v0.16.0:把原来 20+ 个修饰符的一条长链拆成几段(CI 实测 body 单表达式
    // 会让 Swift 类型检查超时 —— "unable to type-check this expression in reasonable time")。
    private var lifecycleContent: some View {
        pencilSyncContent
            .onChange(of: contextReadingEnabled) { _, enabled in
                cancelPendingOCRCharacterRefinement()
                contextReadingGeneration += 1
                contextOCRPage = nil
                readerHandle.coordinator?.setContextReadingMode(enabled, generation: contextReadingGeneration)
                if let cardContent, case .contextual = cardContent {
                    self.cardContent = nil
                    translationRequest = nil
                } else if let cardContent, case .math = cardContent {
                    self.cardContent = nil
                    translationRequest = nil
                }
            }
            .task {
                await Task.detached(priority: .utility) {
                    _ = DictionaryStore.shared.isAvailable
                }.value
            }
            .task(id: contextReadingEnabled) {
                guard contextReadingEnabled else { return }
                _ = await Task.detached(priority: .utility) { EnglishReadingTagger.bundled != nil }.value
            }
            .onChange(of: pencilHoverPreview) { _, enabled in
                if !enabled { readerHandle.coordinator?.clearHover() }
            }
            .onChange(of: currentPage) { _, page in
                scheduleTranslationPrefetch()
                if pendingOCRCharacterRefinement?.initiatingViewPage != page {
                    cancelPendingOCRCharacterRefinement()
                }
            }
            .onChange(of: resolvedURL) { _, _ in
                cancelPendingOCRCharacterRefinement()
            }
            .onChange(of: translationModelID) { _, _ in scheduleTranslationPrefetch() }
            .onChange(of: translationBackend) { _, _ in scheduleTranslationPrefetch() }
            .onChange(of: capturing) { _, active in
                if active {
                    readerHandle.coordinator?.clearHover()
                    if formulaCircleActive { setFormulaCircle(false) }
                }
            }
            .onChange(of: arcAnchor != nil) { _,open in if open { readerHandle.coordinator?.clearHover(); wordInteraction.clear() } }
            .onChange(of: markMode) { _, on in
                // v0.24.0:按书记住「选词 / 书写」状态,退出再进来不再被重置
                UserDefaults.standard.set(on, forKey: "pencil.doc.\(doc.sha256).mark")
                UserDefaults.standard.set(on, forKey: "readerMarkMode")
                DiagLog.log("reader: markMode=\(on) saved")
                if on {
                    translationPrefetch?.cancel()
                    cancelPendingOCRCharacterRefinement()
                    if formulaCircleActive { setFormulaCircle(false) }
                }
            }
            .onChange(of: dockBounds) { _, size in
                // v0.24.0:容器尺寸变化(旋转/分屏)时按归一化比例重新落位
                arcAnchor = nil
                guard size.width > 1, dockDragOrigin == nil else { return }
                dockOffset = ToolDockPosition.clamp(
                    ToolDockPosition.load(docSha: doc.sha256, bounds: size),
                    bounds: size,
                    dockSize: dockSize
                )
            }
            .onAppear {
                pencilTools.attachDocument(doc.sha256)
                // v0.30.0:双页并排已取消,旧设置一律回落到纵向连续
                if layoutMode == "twoUp" { layoutMode = "vertical" }
                // v0.28.0:装回按书状态后强制套一次 —— 新 provider/新叠层必须拿到完整状态,
                // 不能指望“值没变所以不用套”(这正是重进文档后工具不生效的根因)。
                DispatchQueue.main.async { applyPencilTool(force: true) }
            }
    }

    private var pencilSyncContent: some View {
        sceneContent
            // v0.28.0:所有工具属性共用一个 stateRevision。以前每加一个参数就要记得补一条
            // onChange(v0.25.0 漏了 shapeKind 就是这么出的问题);现在漏挂的整类 bug 消失。
            .onChange(of: pencilTools.stateRevision) { _, _ in applyPencilTool() }
    }

    private var sceneContent: some View {
        sheetContent
            .onReceive(NotificationCenter.default.publisher(for:PencilInkStore.didFail)) { note in
                if note.object as? String == doc.sha256 { inkSaveFailed = true }
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)) { _ in
                translationPrefetch?.cancel()
                Task { await LocalContextTranslation.shared.evict() }
            }
            .onReceive(NotificationCenter.default.publisher(for: ProcessInfo.thermalStateDidChangeNotification)) { _ in
                if ProcessInfo.processInfo.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue {
                    translationPrefetch?.cancel()
                }
            }
            .alert("笔迹暂未保存",isPresented:$inkSaveFailed) {
                Button("重试保存") { readerHandle.coordinator?.retrySavingInk() }
                Button("稍后",role:.cancel) {}
            } message: {
                Text("当前笔迹保留在此窗口中。请保持窗口打开，稍后重试保存。")
            }
            .onChange(of: scenePhase) { _, phase in
                if phase != .active {
                    translationPrefetch?.cancel()
                    readerHandle.coordinator?.stopReadingSpeech()
                    saveProgressNow()
                } else {
                    // v0.28.0:回到前台重臂一次(系统可能已经重建了 PDFView 内部层级)
                    applyPencilTool(force: true)
                }
            }
            .onDisappear {
                translationPrefetch?.cancel()
                readerHandle.coordinator?.stopReadingSpeech()
                // v0.24.0:退出阅读只落盘,不再重置工具 —— 上次用什么笔、是否在书写,
                // 下次进这本书原样恢复(用户反馈:回到主界面再进来工具被重置了)。
                activeDocumentOCRRunID = nil
                cancelPendingOCRCharacterRefinement()
                ocrRunning = false
                arcAnchor = nil
                readerHandle.coordinator?.setMarkMode(false)
                DiagLog.log("reader: disappear (mark=\(markMode) tool=\(pencilTools.kind.rawValue))")
                UserDefaults.standard.set(markMode, forKey: "pencil.doc.\(doc.sha256).mark")
                saveProgressNow()
            }
    }

    private var sheetContent: some View {
        primarySheetContent
            .readerPanel(isPresented:$showToolCustomization,title:"弧形工具设置") { PencilArcToolSettingsView(session:pencilTools) }
            .readerPanel(isPresented: $showAnalyze, title: "词频分析") {
                if let resolvedURL {
                    VocabAnalyzeSheet(
                        url: resolvedURL,
                        docSha: doc.sha256,
                        store: VocabStore(db: store.db)
                    )
                }
            }
            .readerPanel(isPresented: $showPageJump, title: "跳转页面") {
                PageJumpSheet(
                    pageCount: doc.pageCount,
                    current: currentPage,
                    url: resolvedURL
                ) { target in
                    readerHandle.coordinator?.go(toPage: target)
                    currentPage = min(max(target, 0), doc.pageCount - 1)
                }
                .presentationDetents([.medium, .large])
            }
            .readerPanel(isPresented:$exportFailed,title:"导出失败") {
                VStack { Text("生成批注版 PDF 时出错，请重试。"); Button("好") { exportFailed = false } }.padding()
            }
            .sheet(item: $shareFile) { item in
                ActivityShareView(items: [item.url])
            }
            .readerPanel(isPresented: $showThumbnails, title: "页面缩略图") {
                if let doc = readerHandle.coordinator?.document {
                    PageThumbnailSheet(document: doc, currentPage: currentPage) { target in
                        readerHandle.coordinator?.go(toPage: target)
                        currentPage = target
                    }
                }
            }
            .readerPanel(isPresented:$confirmClearInk,title:"清空本页手写") {
                VStack(spacing:16) {
                    Text("只清除当前页的笔迹，清空后可用撤销恢复。")
                    Button("清空",role:.destructive) { readerHandle.coordinator?.clearCurrentPageInk(); confirmClearInk = false }
                    Button("取消") { confirmClearInk = false }
                }.padding()
            }
            .environment(\.readerPanelTrailingInset, focusMode ? 0 : 64)
            .onChange(of: layoutMode) { _, mode in
                readerHandle.coordinator?.setLayoutMode(mode)
            }
            // Panels retain independent state; opening one only clears transient hover/arc UI.
            .onChange(of: anySheetOpen) { _, open in
                if open { arcAnchor = nil; wordInteraction.clear() }
            }
            // 进入书写模式同理:底下是工具条,卡片压在上面同样拉不出来
            .onChange(of: markMode) { _, writing in
                if writing { dismissFloatingCard() }
            }
    }

    /// 当前是否有任何弹层/面板打开(词卡之外的一切)
    private var anySheetOpen: Bool {
        showPageJump || showSettings || showVocab || showGraph || showOutline || showSearch || showAnalyze || showThumbnails || confirmClearInk || exportFailed || showToolCustomization
    }

    private var contextPageOCRTaskKey: ContextPageOCRTaskKey? {
        guard !markMode, let resolvedURL else { return nil }
        return ContextPageOCRTaskKey(documentSHA256: doc.sha256,
                                     url: resolvedURL,
                                     pageIndex: currentPage,
                                     contextReadingEnabled: contextReadingEnabled,
                                     generation: contextReadingGeneration)
    }

    private var contextOCRCharacterRefinementTaskKey: OCRCharacterRefinementTaskKey? {
        guard !markMode,
              contextReadingEnabled,
              let resolvedURL,
              let pending = pendingOCRCharacterRefinement,
              pending.initiatingViewPage == currentPage,
              pending.request.documentSHA256 == doc.sha256,
              pending.request.generation == contextReadingGeneration else { return nil }
        return OCRCharacterRefinementTaskKey(request: pending.request,
                                             url: resolvedURL,
                                             documentSHA256: doc.sha256,
                                             contextReadingEnabled: contextReadingEnabled,
                                             generation: contextReadingGeneration,
                                             viewPage: currentPage)
    }

    private func cancelPendingOCRCharacterRefinement() {
        guard let pending = pendingOCRCharacterRefinement else { return }
        readerHandle.coordinator?.finishOCRCharacterRefinement(pending.request, outcome: .cancelled)
        pendingOCRCharacterRefinement = nil
    }

    private func isCurrentOCRCharacterRefinement(_ key: OCRCharacterRefinementTaskKey) -> Bool {
        guard !Task.isCancelled,
              !markMode,
              contextReadingEnabled,
              resolvedURL == key.url,
              doc.sha256 == key.documentSHA256,
              contextReadingGeneration == key.generation,
              currentPage == key.viewPage,
              let pending = pendingOCRCharacterRefinement else { return false }
        return pending.request == key.request && pending.initiatingViewPage == key.viewPage
    }

    private func runOCRCharacterRefinement(for key: OCRCharacterRefinementTaskKey) async {
        var outcome: ContextOCRRefinementOutcome = .cancelled
        defer {
            readerHandle.coordinator?.finishOCRCharacterRefinement(key.request, outcome: outcome)
            if pendingOCRCharacterRefinement?.request.id == key.request.id {
                pendingOCRCharacterRefinement = nil
            }
        }

        guard isCurrentOCRCharacterRefinement(key) else { return }
        do {
            let page = try await ContextOCRWorker.shared.refineContextLine(
                url: key.url,
                documentSHA256: key.documentSHA256,
                pageIndex: key.request.pageIndex,
                blockID: key.request.blockID,
                db: store.db)
            guard isCurrentOCRCharacterRefinement(key) else { return }

            if let page {
                guard readerHandle.coordinator?.installContextOCRPage(page, generation: key.generation) == true else {
                    DiagLog.log("context OCR geometry: rejected install sha=\(key.documentSHA256.prefix(8)) page=\(key.request.pageIndex)")
                    outcome = .failed
                    return
                }
                if key.request.pageIndex == currentPage {
                    contextOCRPage = page
                    activeContextOCRRunID = nil
                }
            }
            outcome = .completed
        } catch is CancellationError {
            outcome = .cancelled
        } catch let error as OCRCharacterRefinementError {
            if case .cancelled = error {
                outcome = .cancelled
            } else if !Task.isCancelled, isCurrentOCRCharacterRefinement(key) {
                DiagLog.log("context OCR geometry: failed sha=\(key.documentSHA256.prefix(8)) page=\(key.request.pageIndex) block=\(key.request.blockID.prefix(12)) error=\(error.localizedDescription)")
                outcome = .failed
            }
        } catch {
            if !Task.isCancelled, isCurrentOCRCharacterRefinement(key) {
                DiagLog.log("context OCR geometry: failed sha=\(key.documentSHA256.prefix(8)) page=\(key.request.pageIndex) block=\(key.request.blockID.prefix(12)) error=\(error.localizedDescription)")
                outcome = .failed
            }
        }
    }

    private var documentOCRTaskKey: DocumentOCRTaskKey? {
        guard let resolvedURL else { return nil }
        return DocumentOCRTaskKey(documentSHA256: doc.sha256,
                                  url: resolvedURL,
                                  contextReadingEnabled: contextReadingEnabled,
                                  generation: contextReadingGeneration)
    }

    private func isCurrentContextOCRRun(_ runID: UUID, key: ContextPageOCRTaskKey) -> Bool {
        activeContextOCRRunID == runID && contextPageOCRTaskKey == key
    }

    private func isCurrentDocumentOCRRun(_ runID: UUID, key: DocumentOCRTaskKey) -> Bool {
        activeDocumentOCRRunID == runID && documentOCRTaskKey == key
    }

    /// 收起悬浮词卡与弧形工具盘(v0.37.0)
    private func dismissFloatingCard() {
        if cardContent != nil { cardContent = nil }
        arcAnchor = nil
    }

    private var primarySheetContent: some View {
        chromeContent
            .readerPanel(isPresented: $showGraph, title: "知识图谱") {
                KnowledgeGraphView(model: graphModel, tools: pencilTools, vocab: VocabStore(db: store.db), onSource: { shot in
                    if let page = readerHandle.coordinator?.pdfView?.document?.page(at:shot.pageIndex) {
                        let bounds = page.bounds(for:.cropBox), r = shot.sourceRect
                        let rect = CGRect(x:bounds.minX+r.minX*bounds.width,y:bounds.minY+r.minY*bounds.height,width:r.width*bounds.width,height:r.height*bounds.height)
                        readerHandle.coordinator?.jumpToVocab(target:VocabJumpTarget(docSha:doc.sha256,docTitle:doc.title,page:shot.pageIndex,term:"",rectsJSON:VocabStore.rectsToJSON([rect])))
                    }
                    currentPage = shot.pageIndex
                })
            }
            .readerPanel(isPresented: $showSettings, title: "设置") {
                SettingsView(db: store.db)
            }
            .readerPanel(isPresented: $showVocab, title: "生词本") {
                VocabListView(store: VocabStore(db: store.db), scopeDocSha: doc.sha256, onJump: { target in
                    showVocab = false
                    readerHandle.coordinator?.jumpToVocab(target: target)
                }, docStore: store, onClose: { showVocab = false })
            }
            .readerPanel(isPresented: $showOutline, title: "目录与书签") {
                if let resolvedURL {
                    ReaderOutlineSheet(
                        url: resolvedURL,
                        docSha: doc.sha256,
                        docTitle: doc.title,
                        currentPage: currentPage,
                        bookmarkStore: BookmarkStore(db: store.db),
                        onJump: { page in
                            readerHandle.coordinator?.go(toPage: page)
                            currentPage = page
                        }
                    )
                }
            }
            .readerPanel(isPresented: $showSearch, title: "全文搜索") {
                if let resolvedURL {
                    ReaderSearchSheet(
                        url: resolvedURL,
                        docSha: doc.sha256,
                        docTitle: doc.title,
                        ocrStore: OCRStore(db: store.db),
                        onJump: { target in
                            readerHandle.coordinator?.jumpToVocab(target: target)
                        }
                    )
                }
            }
    }

    private var chromeContent: some View {
        rootContent
            .overlay(alignment: .top) {
                readerTopOverlay
                    .onGeometryChange(for: CGFloat.self) { proxy in
                        proxy.frame(in: .global).maxY
                    } action: { measuredMaxY in
                        guard measuredMaxY.isFinite else { return }
                        if let currentMaxY = readerTopOverlayGlobalMaxY,
                           abs(currentMaxY - measuredMaxY) <= 0.5 {
                            return
                        }
                        readerTopOverlayGlobalMaxY = measuredMaxY
                    }
            }
            .overlay {
                dockLayer
            }
            .overlay(alignment: .trailing) {
                if !focusMode { readerActionRail }
            }
            .overlay {
                ReaderSafeAreaGaussianBlurOverlay(
                    pdfViewProvider: { readerHandle.coordinator?.pdfView },
                    isSceneActive: scenePhase == .active
                )
                    .ignoresSafeArea()
                    .allowsHitTesting(false)
            }
            .animation(reduceMotion ? nil : DS.Motion.spring, value: focusMode)
            .animation(reduceMotion ? nil : DS.Motion.spring, value: markMode)
    }

    /// v0.24.0:底部工具区 —— 用 GeometryReader 拿容器尺寸,让工具条能自由拖动、
    /// 位置按归一化比例记忆(旋转/分屏后仍在相对位置)。非书写态仍是一颗居中胶囊。
    private var dockLayer: some View {
        GeometryReader { geo in
            VStack(spacing: 0) {
                Spacer(minLength: 0)
                readerBottomDock
            }
            .frame(width: geo.size.width, height: geo.size.height, alignment: .bottom)
            .onAppear { updateDockBounds(geo.size) }
            .onChange(of: geo.size) { _, size in updateDockBounds(size) }
        }
    }

    private func updateDockBounds(_ size: CGSize) {
        guard size.width > 1 else { return }
        if abs(size.width - dockBounds.width) > 0.5 || abs(size.height - dockBounds.height) > 0.5 {
            dockBounds = size
        }
    }

    private var rootContent: some View {
        Group {
            if let url = try? store.pdfURL(for: doc), FileManager.default.fileExists(atPath: url.path) {
                reader(for: url)
            } else {
                ContentUnavailableView(
                    "文件缺失",
                    systemImage: "doc.questionmark",
                    description: Text("本地副本不存在,请在文档库中重新导入。")
                )
            }
        }
        .background(DS.paperFixed.ignoresSafeArea())
        .toolbar(.hidden, for: .navigationBar)
        .navigationBarBackButtonHidden(true)
    }

    // MARK: - v0.16.0 Reader Chrome

    @ViewBuilder
    private var readerTopOverlay: some View {
        if focusMode {
            HStack {
                Spacer()
                Button {
                    focusMode = false
                } label: {
                    Label("退出专注", systemImage: "rectangle.expand.vertical")
                        .font(DS.Fonts.caption2)
                        .foregroundStyle(DS.foreground2)
                        .padding(.horizontal, DS.Space.s)
                        .frame(height: 34)
                        .dsFloatingPanel(radius: DS.Radius.pill)
                }
                .buttonStyle(DSPressableButtonStyle())
            }
            .padding(.horizontal, DS.Space.m)
            .padding(.top, DS.Space.xs)
        } else {
            HStack(spacing: DS.Space.x2s) {
                DSIconButton(
                    systemImage: "chevron.left",
                    iconSize: 16,
                    accessibility: "返回文档库"
                ) {
                    closePanel()
                }

                Button {
                    showPageJump = true
                } label: {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(doc.title)
                            .font(DS.Fonts.caption)
                            .fontWeight(.semibold)
                            .foregroundStyle(DS.foreground1)
                            .lineLimit(1)
                        HStack(spacing: 4) {
                            Text("第 \(min(currentPage + 1, doc.pageCount)) / \(doc.pageCount) 页")
                                .font(DS.Fonts.micro.monospacedDigit())
                            Text("· 点按跳转")
                                .font(DS.Fonts.micro)
                        }
                        .foregroundStyle(DS.foreground3)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(DSPressableButtonStyle())
                .accessibilityLabel("第 \(min(currentPage + 1, doc.pageCount)) 页,点按跳转")
                .accessibilityIdentifier("reader.page-indicator")

                DSIconButton(
                    systemImage: "rectangle.compress.vertical",
                    iconSize: 15,
                    accessibility: "进入专注模式"
                ) {
                    focusMode = true
                }

                Menu {
                    if supportsMultipleWindows {
                        Button {
                            openWindow(id: PDFReaderWindowRequest.sceneID, value: PDFReaderWindowRequest(docSha: doc.sha256, page: currentPage))
                        } label: { Label("在新窗口打开当前 PDF", systemImage: "macwindow.badge.plus") }
                    }
                    Button("弧形工具设置") { showToolCustomization = true }
                    Button {
                        setFormulaCircle(!formulaCircleActive)
                    } label: {
                        Label(formulaCircleActive ? "退出圈识公式" : "圈识公式", systemImage: "lasso")
                    }
                    Divider()
                    Toggle(isOn: $nightMode) {
                        Label("夜间模式", systemImage: "moon.fill")
                    }
                    Menu {
                        Button("适应宽度") { readerHandle.coordinator?.zoomToFitWidth() }
                        Button("100%") { readerHandle.coordinator?.zoomToPercent(100) }
                        Button("200%") { readerHandle.coordinator?.zoomToPercent(200) }
                        Button("400%") { readerHandle.coordinator?.zoomToPercent(400) }
                        Button("800%") { readerHandle.coordinator?.zoomToPercent(800) }
                        Button("1500%") { readerHandle.coordinator?.zoomToPercent(1500) }
                        Button("2000%") { readerHandle.coordinator?.zoomToPercent(2000) }
                        Button("4000%") { readerHandle.coordinator?.zoomToPercent(4000) }
                    } label: {
                        Label("缩放", systemImage: "magnifyingglass.circle")
                    }
                    Menu {
                        Button {
                            layoutMode = "vertical"
                        } label: {
                            Label("纵向连续", systemImage: layoutMode == "vertical" ? "checkmark" : "rectangle.portrait")
                        }
                        Button {
                            layoutMode = "horizontal"
                        } label: {
                            Label("横向连续", systemImage: layoutMode == "horizontal" ? "checkmark" : "rectangle")
                        }
                    } label: {
                        Label("页面排布", systemImage: "rectangle.split.2x1")
                    }
                    Button {
                        showThumbnails = true
                    } label: {
                        Label("页面缩略图", systemImage: "square.grid.3x2")
                    }
                    Button(role: .destructive) {
                        confirmClearInk = true
                    } label: {
                        Label("清空本页手写", systemImage: "eraser.line.dashed")
                    }
                    Divider()
                    Button {
                        showSettings = true
                    } label: {
                        Label("设置", systemImage: "gearshape")
                    }
                    Button {
                        exportAnnotatedPDF()
                    } label: {
                        Label("导出批注版 PDF", systemImage: "square.and.arrow.up.on.square")
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 15, weight: .bold))
                        .foregroundStyle(DS.foreground2)
                        .frame(width: 44, height: 44)
                        .background(DS.background4, in: Circle())
                }
                .accessibilityLabel("更多")
                .accessibilityIdentifier("reader.more-menu")
            }
            .frame(maxWidth: 900)
            .padding(8)
            .dsFloatingPanel(radius: DS.Radius.pill)
            .padding(.horizontal, DS.Space.m)
            .padding(.top, DS.Space.xs)
        }
    }

    @ViewBuilder
    private var readerBottomDock: some View {
        if markMode {
            PencilPaletteView(
                session: pencilTools,
                onUndo: { readerHandle.coordinator?.undoInk() },
                onRedo: { readerHandle.coordinator?.redoInk() },
                onExitWriting: { markMode = false },
                onCircleFormula: { setFormulaCircle(true) },
                onDockDragChanged: { translation in handleDockDrag(translation) },
                onDockDragEnded: { endDockDrag() },
                onDockReset: { resetDock() }
            )
            .background(
                DockSizeReader { size in
                    if abs(size.width - dockSize.width) > 0.5 || abs(size.height - dockSize.height) > 0.5 {
                        dockSize = size
                    }
                }
            )
            .offset(x: dockOffset.width, y: dockOffset.height)
            .scaleEffect(dockDragActive ? 1.03 : 1)
            .shadow(color: .black.opacity(dockDragActive ? 0.18 : 0), radius: dockDragActive ? 18 : 0, y: 8)
            .padding(.horizontal, DS.Space.m)
            .padding(.bottom, DS.Space.s)
            .animation(dockDragActive || reduceMotion ? nil : DS.Motion.spring, value: dockOffset)
            .animation(reduceMotion ? nil : DS.Motion.quickSpring, value: dockDragActive)
            .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
        } else if !focusMode || formulaCircleActive {
            VStack(spacing: DS.Space.xs) {
                if formulaCircleActive {
                    Text(formulaCircleMessage ?? "用 Apple Pencil 沿公式外缘画圈，抬笔识别")
                        .font(DS.Fonts.caption)
                        .foregroundStyle(DS.foreground1)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .dsFloatingPanel(radius: DS.Radius.pill)
                        .accessibilityIdentifier("reader.formula-circle-instruction")
                }
                HStack(spacing: 3) {
                    readingModeSegment(
                        title: "阅读模式",
                        systemImage: "text.cursor",
                        active: !formulaCircleActive
                    ) { setFormulaCircle(false) }
                    readingModeSegment(
                        title: "标记模式",
                        systemImage: "pencil.tip",
                        active: false
                    ) {
                        if formulaCircleActive { setFormulaCircle(false) }
                        markMode = true
                    }
                    readingModeSegment(
                        title: "圈识公式",
                        systemImage: "function",
                        active: formulaCircleActive
                    ) { setFormulaCircle(!formulaCircleActive) }
                    .accessibilityIdentifier("reader.formula-circle-tool")
                }
                .padding(4)
                .dsFloatingPanel(radius: DS.Radius.pill)
            }
            .padding(.bottom, DS.Space.m)
            .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
        }
    }

    private func setFormulaCircle(_ active: Bool) {
        guard let coordinator = readerHandle.coordinator else { return }
        if active {
            if markMode {
                markMode = false
                coordinator.setMarkMode(false)
            }
            arcAnchor = nil
            wordInteraction.clear()
            translationPrefetch?.cancel()
        }
        formulaCircleActive = active
        formulaCircleMessage = nil
        coordinator.setFormulaCircleActive(active)
    }

    /// Reading actions live next to the page rather than in the document header.
    private var readerActionRail: some View {
        VStack(spacing: DS.Space.xs) {
            DSIconButton(systemImage: "magnifyingglass", accessibility: "全文搜索") { showSearch.toggle() }
            DSIconButton(systemImage: "list.bullet.indent", accessibility: "目录与书签") { showOutline.toggle() }
            Rectangle().fill(DS.foreground3.opacity(0.2)).frame(width: 24, height: 1)
            DSIconButton(systemImage: "text.book.closed", accessibility: "生词本") { showVocab.toggle() }
            DSIconButton(systemImage: "point.3.connected.trianglepath.dotted", accessibility: "知识图谱") { showGraph.toggle() }
            DSIconButton(systemImage: "chart.bar.doc.horizontal", accessibility: "词频分析") { showAnalyze.toggle() }
        }
        .padding(4)
        .dsFloatingPanel()
        .padding(.trailing, DS.Space.xs)
        .transition(reduceMotion ? .opacity : .move(edge: .trailing).combined(with: .opacity))
    }

    // MARK: - v0.24.0 工具条拖动

    private func handleDockDrag(_ translation: CGSize) {
        if dockDragOrigin == nil {
            dockDragOrigin = dockOffset
            dockDragActive = true
        }
        let base = dockDragOrigin ?? .zero
        let raw = CGSize(width: base.width + translation.width, height: base.height + translation.height)
        dockOffset = ToolDockPosition.clamp(raw, bounds: dockBounds, dockSize: dockSize)
    }

    private func endDockDrag() {
        let snapped = ToolDockPosition.snapped(dockOffset, bounds: dockBounds, dockSize: dockSize)
        dockDragActive = false
        dockDragOrigin = nil
        withAnimation(reduceMotion ? nil : DS.Motion.spring) { dockOffset = snapped }
        ToolDockPosition.save(snapped, docSha: doc.sha256, bounds: dockBounds)
        if pencilHaptics { PencilHaptics.selectionCompleted(at: .zero) }
        DiagLog.log("dock: moved to (\(Int(snapped.width)), \(Int(snapped.height)))")
    }

    private func resetDock() {
        withAnimation(reduceMotion ? nil : DS.Motion.spring) { dockOffset = .zero }
        ToolDockPosition.save(.zero, docSha: doc.sha256, bounds: dockBounds)
        if pencilHaptics { PencilHaptics.selectionCompleted(at: .zero) }
        DiagLog.log("dock: reset")
    }

    private func readingModeSegment(
        title: String,
        systemImage: String,
        active: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: systemImage)
                    .font(.system(size: 13, weight: .semibold))
                Text(title)
                    .font(DS.Fonts.caption2)
            }
            .foregroundStyle(active ? DS.accent : DS.foreground3)
            .padding(.horizontal, DS.Space.s)
            .frame(minHeight: 44)
            .background(DSReliefSurface(radius: 18, inset: active))
            .contentShape(RoundedRectangle(cornerRadius: DS.Radius.sharp))
        }
        .buttonStyle(DSPressableButtonStyle())
        .accessibilityAddTraits(active ? .isSelected : AccessibilityTraits())
    }

    /// v0.14.0:把当前笔具同步给预览画布的协调器
    private func applyPencilTool(force: Bool = false) {
        readerHandle.coordinator?.applyToolSession(force: force)
    }

    /// v0.6.9:选词后自动发音(设置项,默认关;美音)
    private func autoSpeak(_ term: String) {
        guard autoSpeakOnSelect else { return }
        SpeechService.shared.speak(term, language: SpeechService.usVoice)
    }

    /// 词卡 ↔ 生词本桥，选中单词时保留原文位置。
    private var cardVocab: CardVocabBridge {
        let vs = VocabStore(db: store.db)
        return CardVocabBridge(
            query: { key in
                (collected: vs.entryId(forLemma: key) != nil,
                 occurrenceCount: vs.occurrenceCount(forLemma: key))
            },
            excludedSenses: { key in vs.excludedSenseIndices(forLemma: key) },
            setSense: { key, idx, keep in vs.setSenseSelection(forLemma: key, idx: idx, keep: keep) },
            collect: { key, surface in readerHandle.coordinator?.collectWord(key:key,surface:surface) ?? false }
        )
    }

    private func reader(for url: URL) -> some View {
        pdfArea.transaction { $0.animation = nil }
            .overlay { if nightMode { Color.black.opacity(0.52).allowsHitTesting(false) } }
            .animation(.easeInOut(duration:0.2),value:nightMode)
            .overlay { wordOverlay }
            .animation(reduceMotion ? nil : .easeOut(duration:0.18),value:cardContent)
            .overlay { arcOverlay }
            .animation(reduceMotion ? nil : DS.Motion.spring,value:arcAnchor)
            .overlay { captureOverlay }
            .overlay(alignment:.bottom) { captureToast }
#if DEBUG
            .overlay(alignment: .topLeading) {
                if ProcessInfo.processInfo.arguments.contains("--human-reading-audit") {
                    HumanReadingAuditSnapshotView(handle: readerHandle)
                }
            }
            .overlay(alignment: .bottomTrailing) {
                if formulaCircleActive && ProcessInfo.processInfo.arguments.contains("--human-reading-audit-circle") {
                    Button("回放测试圈") {
                        readerHandle.coordinator?.replayFormulaCircleAudit()
                    }
                    .accessibilityIdentifier("reader.audit-replay-formula-circle")
                    .padding(.trailing, 8)
                    .padding(.bottom, 120)
                }
            }
#endif
            // PDFKit and every coordinate-based overlay share this full-bleed root;
            // the reader chrome remains composed by chromeContent in the safe area.
            .ignoresSafeArea()
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("reader.canvas-root")
    }

    private func closeReaderCard() {
        if let cardContent, case .contextual = cardContent {
            readerHandle.coordinator?.dismissSelection()
            translationRequest = nil
        } else if let cardContent, case .math = cardContent {
            readerHandle.coordinator?.dismissSelection()
            translationRequest = nil
        }
        cardContent = nil
    }

    private var wordOverlay: some View {
    GeometryReader { geo in
        let globalMinY = geo.frame(in: .global).minY
        let measuredReserve = (readerTopOverlayGlobalMaxY ?? globalMinY) - globalMinY
        let reserveTop = measuredReserve.isFinite ? max(0, measuredReserve) : 0
        if let content = cardContent {
            FloatingCardWindow(
                content: content,
                bounds: geo.size,
                onClose: closeReaderCard,
                onSelectWord: { word in
                    autoSpeak(word)
                },
                vocab: cardVocab,
                translationRequest:translationRequest,
                contextReadingEnabled:contextReadingEnabled,
                reserveTop: reserveTop,
                mathSourceImage: currentSelectionInfo?.mathSourceImage,
                selectWholeFormula: readerHandle.coordinator?.canSelectWholeFormula == true
                    ? { readerHandle.coordinator?.selectWholeFormula() } : nil,
                selectPhrase: readerHandle.coordinator?.canExpandReadingPhrase == true
                    ? { readerHandle.coordinator?.selectReadingPhrase() } : nil,
                speakSelection: readerHandle.coordinator?.canSpeakReadingSelection == true
                    ? { readerHandle.coordinator?.speakReadingSelection(fullContext: $0) } : nil,
                pauseSpeech: { readerHandle.coordinator?.toggleReadingSpeech() }
            )
        }
        // Pencil 悬停释义使用独立气泡，长释义可滚动。
        if let preview = wordInteraction.preview {
            HoverTipView(
                term: preview.term,
                detail: preview.detail,
                anchor: preview.point,
                bounds: geo.size,
                contextualSelection: preview.contextualSelection,
                contextualTranslationEnabled: contextReadingEnabled
            )
        }
    }
    }
    private var arcOverlay: some View {
    GeometryReader { geo in
        if let arcAnchor {
            PencilArcMenu(
                session: pencilTools,
                anchor: arcAnchor,
                bounds: geo.size,
                marking: markMode,
                canUndo: inkUndoRevision >= 0 && (readerHandle.coordinator?.canUndoInk ?? false),
                canRedo: readerHandle.coordinator?.canRedoInk ?? false,
                onUndo: { readerHandle.coordinator?.undoInk(); inkUndoRevision += 1 },
                onRedo: { readerHandle.coordinator?.redoInk(); inkUndoRevision += 1 },
                onScreenshot: { capturing = true },
                onMode: { markMode.toggle() },
                onSelect: { markMode = true },
                onDismiss: { self.arcAnchor = nil }
            )
        }
    }
    }
    @ViewBuilder private var captureOverlay: some View {
        if capturing { GraphCaptureOverlay(onCancel:{ capturing = false },onConfirm:capture) }
    }
    @ViewBuilder private var captureToast: some View {
        if let captureMessage {
            HStack {
                if let captureThumbnail { Image(uiImage:captureThumbnail).resizable().scaledToFit().frame(width:48,height:36).accessibilityHidden(true) }
                Text(captureMessage)
                if let id = lastCaptureId {
                    Button("撤销") {
                        graphModel.checkpoint(); graphModel.graph.delete(id); graphModel.save(immediate:true)
                        self.captureMessage = nil; lastCaptureId = nil; captureThumbnail = nil
                    }
                }
            }.padding().background(.regularMaterial,in:RoundedRectangle(cornerRadius:12)).padding(.bottom,100)
        }
    }

    private func capture(_ rect: CGRect) {
        capturing = false
        captureThumbnail = nil
        guard let view = readerHandle.coordinator?.pdfView else { return }
        do {
            let result = try GraphCapture.render(view: view, rect: rect, docId: doc.sha256, ink: PencilInkStore(db: store.db))
            Task { @MainActor in
                await graphModel.load()
                guard graphModel.loaded else { captureMessage = graphModel.error; return }
                let id = UUID().uuidString, imageName = UUID().uuidString + ".png", thumbName = UUID().uuidString + ".jpg"
                do {
                    let image = result.image
                    try await Task.detached(priority: .utility) {
                        guard let data = image.pngData() else { throw CocoaError(.fileWriteUnknown) }
                        try data.write(to: GraphAssets.url(imageName), options: .atomic)
                        let format = UIGraphicsImageRendererFormat(); format.scale = 1
                        let size = CGSize(width:300,height:300*image.size.height/image.size.width)
                        let thumb = UIGraphicsImageRenderer(size:size,format:format).image { _ in image.draw(in:CGRect(origin:.zero,size:size)) }
                        try thumb.jpegData(compressionQuality:0.8)?.write(to:GraphAssets.url(thumbName),options:.atomic)
                    }.value
                    let bottom = graphModel.graph.nodes.map { $0.frame.maxY }.max() ?? -40
                    let shot = GraphScreenshot(imagePath:imageName,thumbPath:thumbName,sourceDocId:doc.sha256,pageIndex:result.page,sourceRect:result.normalized,words:result.words,ocrStatus:result.words.isEmpty ? "pending" : "done")
                    graphModel.checkpoint()
                    graphModel.graph.nodes.append(KnowledgeNode(id:id,graphId:graphModel.graph.id,kind:.screenshot,frame:CGRect(x:0,y:bottom+40,width:300,height:300*image.size.height/image.size.width+GraphConfig.headerHeight),zIndex:graphModel.graph.nodes.count,screenshot:shot))
                    graphModel.save(immediate:true); captureMessage = "已加入知识图谱"; captureThumbnail = image; lastCaptureId = id
                    if result.words.isEmpty {
                        let words = (try? await Task.detached(priority:.utility) { try GraphCapture.recognize(image) }.value) ?? []
                        if let index = graphModel.graph.nodes.firstIndex(where: { $0.id == id }) {
                            graphModel.graph.nodes[index].screenshot?.words = words
                            graphModel.graph.nodes[index].screenshot?.ocrStatus = words.isEmpty ? "failed" : "done"
                            graphModel.save(immediate:true)
                        }
                    }
                    try? await Task.sleep(nanoseconds:4_000_000_000)
                    if lastCaptureId == id { captureMessage = nil; lastCaptureId = nil; captureThumbnail = nil }
                } catch { captureMessage = error.localizedDescription }
            }
        } catch { captureMessage = error.localizedDescription }
    }

    /// v0.11.0(M6):扫描版自动 OCR(每文档一次;进度显示;完成后通知协调器刷新词框缓存)。
    private func runOCROnce(for key: DocumentOCRTaskKey) async {
        guard !Task.isCancelled, documentOCRTaskKey == key else { return }
        let runID = UUID()
        activeDocumentOCRRunID = runID
        defer {
            if activeDocumentOCRRunID == runID {
                activeDocumentOCRRunID = nil
                ocrRunning = false
            }
        }
        ocrRunning = false
        ocrDone = 0
        ocrTotal = 0

        let ocrStore = OCRStore(db: store.db)
        if ocrStore.isDone(docSha: key.documentSHA256) {
            DiagLog.log("ocr: already done sha=\(key.documentSHA256.prefix(8))")
            return
        }

        do {
            if key.contextReadingEnabled {
                let total = try await ContextOCRWorker.shared.pageCount(
                    url: key.url,
                    documentSHA256: key.documentSHA256)
                try Task.checkCancellation()
                guard isCurrentDocumentOCRRun(runID, key: key) else { return }

                ocrRunning = true
                ocrTotal = total
                ocrDone = 0
                DiagLog.log("ocr: start actor pages=\(total) sha=\(key.documentSHA256.prefix(8))")
                for pageIndex in 0..<total {
                    try Task.checkCancellation()
                    _ = try await ContextOCRWorker.shared.recognizeLegacyPage(
                        url: key.url,
                        documentSHA256: key.documentSHA256,
                        pageIndex: pageIndex,
                        store: ocrStore)
                    try Task.checkCancellation()
                    guard isCurrentDocumentOCRRun(runID, key: key) else { return }
                    ocrDone = pageIndex + 1
                    readerHandle.coordinator?.ocrDidFinish()
                    await Task.yield()
                }
                try Task.checkCancellation()
                guard isCurrentDocumentOCRRun(runID, key: key) else { return }
                ocrStore.markDone(docSha: key.documentSHA256)
            } else {
                ocrRunning = true
                ocrDone = 0
                ocrTotal = max(doc.pageCount, 1)
                DiagLog.log("ocr: start legacy (scanned doc) sha=\(key.documentSHA256.prefix(8))")
                await OCRService.run(url: key.url, docSha: key.documentSHA256, store: ocrStore) { current, total in
                    DispatchQueue.main.async {
                        guard isCurrentDocumentOCRRun(runID, key: key) else { return }
                        readerHandle.coordinator?.ocrDidFinish()
                        ocrDone = current
                        ocrTotal = total
                    }
                }
                try Task.checkCancellation()
                guard isCurrentDocumentOCRRun(runID, key: key) else { return }
                guard ocrStore.isDone(docSha: key.documentSHA256) else {
                    throw ContextOCRWorkerError.invalidDocument
                }
            }

            guard isCurrentDocumentOCRRun(runID, key: key) else { return }
            ocrRunning = false
            readerHandle.coordinator?.ocrDidFinish()
            DiagLog.log("ocr: done sha=\(key.documentSHA256.prefix(8)) context=\(key.contextReadingEnabled)")
        } catch is CancellationError {
            DiagLog.log("ocr: cancelled sha=\(key.documentSHA256.prefix(8))")
        } catch ContextOCRRecognitionError.cancelled {
            DiagLog.log("ocr: cancelled sha=\(key.documentSHA256.prefix(8))")
        } catch {
            guard !Task.isCancelled, isCurrentDocumentOCRRun(runID, key: key) else { return }
            DiagLog.log("ocr: failed sha=\(key.documentSHA256.prefix(8)) error=\(error.localizedDescription)")
        }
    }

    private func runCurrentPageContextOCR(for key: ContextPageOCRTaskKey, runID: UUID) async {
        guard key.contextReadingEnabled, isCurrentContextOCRRun(runID, key: key) else { return }
        defer {
            if activeContextOCRRunID == runID { activeContextOCRRunID = nil }
        }
        do {
            try Task.checkCancellation()
            let page = try await ContextOCRWorker.shared.recognizeContextPage(
                url: key.url,
                documentSHA256: key.documentSHA256,
                pageIndex: key.pageIndex,
                db: store.db)
            try Task.checkCancellation()
            guard isCurrentContextOCRRun(runID, key: key) else { return }

            contextOCRPage = page
            if page != nil {
                readerHandle.coordinator?.ocrDidFinish()
                DiagLog.log("context OCR: page ready sha=\(key.documentSHA256.prefix(8)) page=\(key.pageIndex)")
            }
        } catch is CancellationError {
            // A replacement key owns all subsequent state updates.
        } catch ContextOCRRecognitionError.cancelled {
            // OCR cancellation is not reported as a failure or as an empty page.
        } catch {
            guard !Task.isCancelled, isCurrentContextOCRRun(runID, key: key) else { return }
            contextOCRPage = nil
            DiagLog.log("context OCR: failed sha=\(key.documentSHA256.prefix(8)) page=\(key.pageIndex) error=\(error.localizedDescription)")
        }
    }

    /// v0.12.0(M7):导出批注版 PDF(高亮 + 手写烧录;后台生成 → 分享面板)
    private func exportAnnotatedPDF() {
        guard let url = resolvedURL else { return }
        let sha = doc.sha256
        let db = store.db
        exportProgress = "生成批注版 PDF…"
        Task { @MainActor in
            let result = await Task.detached(priority: .userInitiated) { () -> URL? in
                try? AnnotatedPDFExporter.export(
                    url: url,
                    docSha: sha,
                    vocab: VocabStore(db: db),
                    ink: PencilInkStore(db: db)
                )
            }.value
            exportProgress = nil
            if let result {
                shareFile = ShareFileItem(url: result)
            } else {
                exportFailed = true
            }
        }
    }

    private var pdfArea: some View {
        Group {
            if pdfLoadFailed {
                ContentUnavailableView {
                    Label("文档暂时无法打开", systemImage: "doc.badge.ellipsis")
                } description: {
                    Text("可重试读取原文件；若仍失败，请重新导入 PDF。原文件与批注会保留。")
                } actions: {
                    Button("重新打开原文件") {
                        resolvedURL = try? store.pdfURL(for: doc)
                        pdfLoadAttempt += 1
                        pdfLoadFailed = false
                    }.buttonStyle(DSPillButtonStyle())
                }
            } else if let resolvedURL {
                PDFKitView(
                    url: resolvedURL,
                    onLoadFailed: { pdfLoadFailed = true },
                    fallbackURL: try? store.pdfURL(for: doc),
                    restore: doc.readingState,
                    handle: readerHandle,
                    docSha: doc.sha256,
                    vocabStore: VocabStore(db: store.db),
                    inkStore: PencilInkStore(db: store.db),
                    ocrStore: OCRStore(db: store.db),
                    hoverPreviewEnabled: pencilHoverPreview,
                    hapticsEnabled: pencilHaptics,
                    onHoverUpdate: { term, key, point, contextual in
                        translationPrefetch?.cancel()
                        wordInteraction.hover(term,
                                              query: key,
                                              contextualSelection: contextual,
                                              at: point)
                    },
                    onHoverEnd: {
                        wordInteraction.clear()
                        scheduleTranslationPrefetch()
                    },
                    markMode: markMode,
                    onFormulaCircleOutcome: { message in
                        formulaCircleMessage = message
                        if message == nil { formulaCircleActive = false }
                    },
                    contextReadingEnabled: contextReadingEnabled,
                    contextReadingGeneration: contextReadingGeneration,
                    contextOCRPage: contextOCRPage,
                    onOCRCharacterRefinementRequested: { request in
                        guard resolvedURL != nil,
                              contextReadingEnabled,
                              !markMode,
                              request.documentSHA256 == doc.sha256,
                              request.generation == contextReadingGeneration else {
                            readerHandle.coordinator?.finishOCRCharacterRefinement(request, outcome: .cancelled)
                            return
                        }
                        if let pending = pendingOCRCharacterRefinement,
                           pending.request.id != request.id {
                            readerHandle.coordinator?.finishOCRCharacterRefinement(pending.request, outcome: .cancelled)
                        }
                        pendingOCRCharacterRefinement = PendingOCRCharacterRefinement(
                            request: request,
                            initiatingViewPage: currentPage)
                    },
                    toolSession: pencilTools,
                    onPencilSqueeze: { point in
                        guard !capturing, !formulaCircleActive else { return }
                        if arcAnchor != nil { arcAnchor = nil; return }
                        if !markMode, wordInteraction.squeeze() { return }
                        // v0.19.0:挤压 = 开关工具栏 —— 第一次打开弧形工具盘,再挤一次收起
                        withAnimation(reduceMotion ? nil : DS.Motion.quickSpring) {
                            if arcAnchor == nil {
                                arcAnchor = point
                            } else {
                                arcAnchor = nil
                            }
                        }
                    },
                    onFocusToggle: {
                        withAnimation(reduceMotion ? nil : .easeInOut(duration: DS.Motion.base)) { focusMode.toggle() }
                    },
                    jumpTarget: jumpTarget,
                    onVocabJumpPerformed: { suppressSave = true },
                    onVocabWordTap: { term in
                        cardContent = .word(term)
                    },
                    onPageChanged: { page in
                        if pendingOCRCharacterRefinement?.initiatingViewPage != page {
                            cancelPendingOCRCharacterRefinement()
                        }
                        currentPage = page
                        scheduleSave()
                    },
                    onSelectionInfo: receiveSelection,
                    onReadingTick: {
                        scheduleSave()
                        scheduleTranslationPrefetch()
                    },
                    onTeardown: {
                        cancelPendingOCRCharacterRefinement()
                        saveProgressNow()
                    },
                    onTranslate: translateSelection
                )
                .id(pdfLoadAttempt)
                .allowsHitTesting(!capturing)
            } else {
                VStack(spacing: 10) {
                    ProgressView()
                    Text("正在准备文档…")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .overlay(alignment: .bottom) {
            if optimizing {
                Text("首次打开:正在生成优化副本…")
                    .font(.caption2)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: DS.Radius.sharp))
                    .padding(.bottom, 44)
            }
        }
        .overlay(alignment: .top) {
            VStack(spacing: 6) {
                // v0.11.0(M6):扫描版 OCR 进度
                if ocrRunning {
                    Text("扫描版文字识别中… \(ocrDone)/\(ocrTotal)")
                        .font(.caption2)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: DS.Radius.sharp))
                        .allowsHitTesting(false)
                }
                // v0.12.0(M7):批注版导出进度
                if let exportProgress {
                    Text(exportProgress)
                        .font(.caption2)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: DS.Radius.sharp))
                        .allowsHitTesting(false)
                }
            }
            .padding(.top, 8)
        }
        .task(id: doc.sha256) {
            let store = self.store
            let doc = self.doc
            optimizing = true
            let url = await Task.detached(priority: .userInitiated) {
                store.normalizedForReading(doc)
            }.value
            guard !Task.isCancelled else { return }
            resolvedURL = url
            optimizing = false
        }
        .task(id: contextPageOCRTaskKey, priority: .userInitiated) {
            guard let key = contextPageOCRTaskKey, key.contextReadingEnabled else { return }
            let runID = UUID()
            activeContextOCRRunID = runID
            contextOCRPage = nil
            await runCurrentPageContextOCR(for: key, runID: runID)
        }
        .task(id: contextOCRCharacterRefinementTaskKey, priority: .userInitiated) {
            guard let key = contextOCRCharacterRefinementTaskKey else { return }
            await runOCRCharacterRefinement(for: key)
        }
        .task(id: documentOCRTaskKey, priority: .utility) {
            guard let key = documentOCRTaskKey else { return }
            await runOCROnce(for: key)
        }
    }

    // Swift 6.3.3 CopyPropagation miscompiles the optional selection borrow in Release.
    @_optimize(none)
    private func receiveSelection(_ info: SelectionInfo?) {
        translationPrefetch?.cancel()
        // v0.6.4:点空白清选区 → 编辑栏与弹窗一起消失(用户要求);选区变化则更新弹窗内容
        guard let info, !info.text.isEmpty else {
            currentSelectionInfo = nil
            cardContent = nil
            translationRequest = nil
            scheduleTranslationPrefetch()
            return
        }
        let contextual = info.contextual
        if let contextual {
            guard contextReadingEnabled,
                  contextual.generation == contextReadingGeneration else {
                currentSelectionInfo = nil
                return
            }
        }
        currentSelectionInfo = info
        if let math = info.mathReadingResult {
            translationRequest = nil
            cardContent = .math(math)
            return
        }
        if let contextual, shouldShowContextualCard(contextual) {
            translationRequest = nil
            cardContent = .contextual(contextual)
            if !info.primaryTerm.isEmpty { autoSpeak(info.primaryTerm) }
            return
        }
        if info.wordCount <= 1, !info.primaryTerm.isEmpty {
            if cardContent != .word(info.primaryTerm) { translationRequest = nil }
            cardContent = .word(info.primaryTerm)
            autoSpeak(info.primaryTerm)
        } else {
            if cardContent != .sentence(info.text,info.wordCount) { translationRequest = nil }
            cardContent = .sentence(info.text, info.wordCount)
        }
    }

    // See the Swift 6.3.3 ownership workaround on receiveSelection.
    @_optimize(none)
    private func translateSelection(_ text: String) {
        if let info = currentSelectionInfo,
           info.text == text || info.mathReadingResult?.sourceText == text,
           (info.contextual == nil
                || info.contextual?.generation == contextReadingGeneration),
           let math = info.mathReadingResult {
            translationRequest = nil
            cardContent = .math(math)
            return
        }
        if let info = currentSelectionInfo,
           info.text == text,
           let contextual = info.contextual,
           contextReadingEnabled,
           contextual.generation == contextReadingGeneration,
           shouldShowContextualCard(contextual) {
            translationRequest = nil
            cardContent = .contextual(contextual)
            return
        }
        let count = WordPicker.countWords(in:text)
        if SelectionGeometry.isSingleWordText(text) {
            cardContent = .word(text)
        } else {
            cardContent = .sentence(text,count)
            translationRequest = SentenceTranslationRequest(text:text)
        }
    }

    private func shouldShowContextualCard(_ selection: ContextualSelection) -> Bool {
        if selection.tokens.count == 1 || selection.verifiedPhraseGroupSpan != nil { return true }
        return (2...8).contains(selection.tokens.count)
            && selection.tokens.allSatisfy { $0.kind == .word || $0.kind == .number }
            && selection.sentenceContext.flatMap(LocalTranslationInput.init(context:)) != nil
    }

    private func scheduleTranslationPrefetch() {
        translationPrefetch?.cancel()
        guard readerIsIdleForTranslation else { return }
        let modelID = translationModelID
        let backend = translationBackend
        translationPrefetch = Task(priority: .utility) { @MainActor in
            do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
            guard canPrefetchTranslation else { return }
            if modelID == TranslationModel.systemID {
                if #available(iOS 26.4, *) { await prefetchAppleTranslation() }
                return
            }
            guard let selections = await readerHandle.coordinator?.visibleTranslationSelections() else { return }
            var seen = Set<LocalTranslationInput>()
            for selection in selections {
                guard canPrefetchTranslation, seen.count < 4 else { return }
                let scope = selection.verifiedPhraseTranslationScope
                let input = scope.flatMap { $0.preferred ? LocalTranslationInput(context: $0.context) : nil }
                    ?? selection.sentenceContext.flatMap(LocalTranslationInput.init(context:))
                guard let input, seen.insert(input).inserted else { continue }
                _ = try? await LocalContextTranslation.shared.translate(input, modelID: modelID, backend: backend)
            }
        }
    }

    private var canPrefetchTranslation: Bool {
        !Task.isCancelled && readerIsIdleForTranslation && !ProcessInfo.processInfo.isLowPowerModeEnabled
            && ProcessInfo.processInfo.thermalState.rawValue < ProcessInfo.ThermalState.serious.rawValue
    }

    private var readerIsIdleForTranslation: Bool {
        contextReadingEnabled && scenePhase == .active && !markMode && !formulaCircleActive
            && !capturing && arcAnchor == nil && cardContent == nil && !wordInteraction.isHovering
    }

    @available(iOS 26.4, *)
    private func prefetchAppleTranslation() async {
        let source = Locale.Language(identifier: StandaloneSentenceTranslationCache.sourceLanguageIdentifier)
        let target = Locale.Language(identifier: StandaloneSentenceTranslationCache.targetLanguageIdentifier)
        guard await LanguageAvailability().status(from: source, to: target) == .installed,
              canPrefetchTranslation,
              let selections = await readerHandle.coordinator?.visibleTranslationSelections() else { return }
        let session = TranslationSession(installedSource: source, target: target)
        var requests: [ContextualTranslationRequest] = []
        for selection in selections {
            guard canPrefetchTranslation, requests.count < 4 else { return }
            guard let request = try? ContextualTranslationRequest.make(for: selection),
                  !requests.contains(request) else { continue }
            requests.append(request)
            _ = try? await AppleContextualTranslationAdapter.translate(request, using: session, cancelOwnedSession: true)
        }
    }

    // MARK: - 阅读位置保存(尾随防抖 2s + 切后台/退出强制保存)

    private func scheduleSave() {
        saveTask?.cancel()
        saveTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard !Task.isCancelled else { return }
            saveProgressNow()
        }
    }

    private func saveProgressNow() {
        // v0.8.0:生词本"一键抵达"预览会话不记忆阅读位置(返回主页进度不被打乱)
        guard !suppressSave else { return }
        guard let state = readerHandle.coordinator?.captureReadingState() else { return }
        try? store.saveReadingState(state, for: doc.sha256)
    }
}

private struct ContextPageOCRTaskKey: Hashable, Sendable {
    let documentSHA256: String
    let url: URL
    let pageIndex: Int
    let contextReadingEnabled: Bool
    let generation: Int
}

private struct PendingOCRCharacterRefinement {
    let request: ContextOCRRefinementRequest
    let initiatingViewPage: Int
}

private struct OCRCharacterRefinementTaskKey: Hashable, Sendable {
    let request: ContextOCRRefinementRequest
    let url: URL
    let documentSHA256: String
    let contextReadingEnabled: Bool
    let generation: Int
    let viewPage: Int
}

private struct DocumentOCRTaskKey: Hashable, Sendable {
    let documentSHA256: String
    let url: URL
    let contextReadingEnabled: Bool
    let generation: Int
}

/// 页码跳转面板:按页码(输入 + 滑杆)/ 按缩略图,两种方式;越界处理。
private struct PageJumpSheet: View {
    let pageCount: Int
    let current: Int
    let onJump: (Int) -> Void

    @Environment(\.readerPanelClose) private var panelClose
    @Environment(\.dismiss) private var dismiss
    private func closePanel() { if let panelClose { panelClose() } else { dismiss() } }
    @StateObject private var loader: ThumbnailLoader
    @State private var mode = 0
    @State private var input = ""
    @State private var sliderValue: Double
    @State private var hint: String?

    init(pageCount: Int, current: Int, url: URL?, onJump: @escaping (Int) -> Void) {
        self.pageCount = pageCount
        self.current = current
        self.onJump = onJump
        _loader = StateObject(wrappedValue: ThumbnailLoader(url: url))
        let current1 = min(max(current + 1, 1), max(pageCount, 1))
        _sliderValue = State(initialValue: Double(current1))
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Picker("选页方式", selection: $mode) {
                    Text("按页码").tag(0)
                    Text("缩略图").tag(1)
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 16)
                .padding(.top, 10)
                .padding(.bottom, 6)

                if mode == 0 {
                    pageForm
                } else {
                    thumbnailGrid
                }
            }
            .navigationTitle("选页")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    if panelClose == nil { Button("完成") { closePanel() } }
                }
            }
            .onDisappear { loader.invalidate() }
        }
    }

    private var pageForm: some View {
        Form {
            Section("输入页码") {
                TextField("1 – \(pageCount)", text: $input)
                    .keyboardType(.numberPad)
                if let hint {
                    Text(hint)
                        .font(.caption)
                        .foregroundStyle(.red)
                }
                Button("跳转") { jumpFromInput() }
                    .disabled(input.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            if pageCount > 1 {
                Section("滑杆") {
                    Slider(value: $sliderValue, in: 1...Double(pageCount), step: 1) { editing in
                        if !editing {
                            onJump(Int(sliderValue.rounded()) - 1)
                            closePanel()
                        }
                    }
                    HStack {
                        Text("第 \(Int(sliderValue.rounded())) 页")
                        Spacer()
                        Text("共 \(pageCount) 页")
                            .foregroundStyle(.secondary)
                    }
                    .font(.footnote)
                }
            }
        }
    }

    private var thumbnailGrid: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 92), spacing: 10)], spacing: 12) {
                    ForEach(0..<pageCount, id: \.self) { index in
                        thumbCell(index)
                            .id(index)
                    }
                }
                .padding(16)
            }
            .onAppear {
                DispatchQueue.main.async {
                    proxy.scrollTo(min(max(current, 0), max(pageCount - 1, 0)), anchor: .center)
                }
                // 提速(v0.6.1):当前页起向后再预取一批,滑动时不空窗
                loader.prefetch(from: max(current - 4, 0), ahead: 24)
            }
        }
    }

    private func thumbCell(_ index: Int) -> some View {
        Button {
            onJump(index)
            closePanel()
        } label: {
            VStack(spacing: 4) {
                ZStack {
                    RoundedRectangle(cornerRadius: 6)
                        .fill(Color(.secondarySystemBackground))
                    if let image = loader.images[index] {
                        Image(uiImage: image)
                            .resizable()
                            .scaledToFit()
                            .clipShape(RoundedRectangle(cornerRadius: 6))
                    }
                }
                .frame(height: 124)
                .overlay(
                    RoundedRectangle(cornerRadius: 6)
                        .stroke(index == current ? Color.accentColor : Color.clear, lineWidth: 2.5)
                )
                Text("\(index + 1)")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(index == current ? .primary : .secondary)
            }
        }
        .buttonStyle(DSPressableButtonStyle())
        .task(id: index) {
            loader.request(index)
        }
    }

    private func jumpFromInput() {
        let trimmed = input.trimmingCharacters(in: .whitespaces)
        guard let n = Int(trimmed) else {
            hint = "请输入数字页码"
            return
        }
        guard n >= 1, n <= pageCount else {
            hint = "页码超出范围,请输入 1 – \(pageCount)"
            return
        }
        onJump(n - 1)
        closePanel()
    }
}
