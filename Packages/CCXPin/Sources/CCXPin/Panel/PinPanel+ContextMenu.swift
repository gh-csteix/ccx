import AppKit
import CCXCore

extension PinPanel {
    // MARK: - Context Menu

    func makeContextMenu() -> NSMenu {
        let menu = NSMenu(title: CCXL10n.text("Pin", zh: "贴图"))
        menu.autoenablesItems = false
        if canShowAnnotationToolbar {
            let toolbarItem = menuItem(
                isToolbarVisible
                    ? CCXL10n.text("Hide Toolbar", zh: "收起工具栏")
                    : CCXL10n.text("Show Toolbar", zh: "显示工具栏"),
                #selector(toggleAnnotationToolbarFromMenu(_:)),
                key: state.isThumbnail ? "" : "e",
                symbol: isToolbarVisible ? "checkmark.circle" : "pencil.tip.crop.circle"
            )
            toolbarItem.keyEquivalentModifierMask = []
            menu.addItem(toolbarItem)
            menu.addItem(.separator())
        }
        let hasTextSelection = isTextSelectionActive && (pinView.textSelectionViewForTesting?.selectedRange().length ?? 0) > 0
        if hasTextSelection {
            menu.addItem(menuItem(
                CCXL10n.text("Copy Selection", zh: "拷贝选中文本"),
                #selector(copySelectedTextFromMenu(_:)),
                key: "c",
                symbol: "doc.on.doc"
            ))
        }
        menu.addItem(menuItem(
            CCXL10n.text("Copy", zh: "拷贝"),
            #selector(copyPin(_:)),
            key: hasTextSelection ? "" : "c",
            symbol: "doc.on.doc"
        ))
        switch content {
        case .image:
            let ocrItem = menuItem(
                CCXL10n.text("Copy Text (OCR)", zh: "识别文字 (OCR)"),
                #selector(recognizeTextFromMenu(_:)),
                key: state.isThumbnail ? "" : "t",
                symbol: "text.viewfinder"
            )
            ocrItem.keyEquivalentModifierMask = []
            menu.addItem(ocrItem)
        case .color:
            menu.addItem(menuItem(CCXL10n.text("Copy HEX", zh: "拷贝 HEX"), #selector(copyHexColor(_:)), symbol: "number"))
            menu.addItem(menuItem(CCXL10n.text("Copy RGB", zh: "拷贝 RGB"), #selector(copyRGBColor(_:)), symbol: "paintpalette"))
            menu.addItem(menuItem(CCXL10n.text("Copy HSL", zh: "拷贝 HSL"), #selector(copyHSLColor(_:)), symbol: "dial.medium"))
        case .text:
            let selectItem = menuItem(
                isTextSelectionActive
                    ? CCXL10n.text("Done Selecting", zh: "完成选择")
                    : CCXL10n.text("Select Text", zh: "选择文本"),
                #selector(toggleTextSelectionFromMenu(_:)),
                key: state.isThumbnail ? "" : "e",
                symbol: isTextSelectionActive ? "checkmark.circle" : "text.cursor"
            )
            selectItem.keyEquivalentModifierMask = []
            selectItem.isEnabled = !state.isThumbnail && !state.isClickThrough
            menu.addItem(selectItem)
        }
        menu.addItem(menuItem(CCXL10n.text("Save PNG", zh: "保存 PNG"), #selector(savePin(_:)), key: "s", symbol: "square.and.arrow.down"))
        let quickSave = menuItem(CCXL10n.text("Quick Save PNG", zh: "快速保存 PNG"), #selector(quickSavePin(_:)), key: "s", symbol: "arrow.down.circle")
        quickSave.keyEquivalentModifierMask = [.command, .shift]
        menu.addItem(quickSave)
        menu.addItem(menuItem(
            CCXL10n.text("Duplicate", zh: "创建副本"),
            #selector(duplicatePin(_:)),
            key: isToolbarVisible ? "" : "d",
            symbol: "plus.square.on.square"
        ))
        menu.addItem(.separator())

        let resetZoomItem = menuItem(CCXL10n.text("Reset Zoom (100%)", zh: "实际大小 (100%)"), #selector(resetZoom(_:)), key: "0", symbol: "1.magnifyingglass")
        resetZoomItem.isEnabled = !state.isThumbnail
        menu.addItem(resetZoomItem)

        let showTransformShortcuts = !isToolbarVisible && !isTextSelectionActive && !state.isThumbnail

        let rotateCW = menuItem(
            CCXL10n.text("Rotate 90°", zh: "顺时针旋转 90°"),
            #selector(rotate90(_:)),
            key: showTransformShortcuts ? "r" : "",
            symbol: "rotate.right"
        )
        rotateCW.keyEquivalentModifierMask = []
        rotateCW.isEnabled = !state.isThumbnail
        menu.addItem(rotateCW)

        let rotateCCW = menuItem(
            CCXL10n.text("Rotate 90° CCW", zh: "逆时针旋转 90°"),
            #selector(rotate270(_:)),
            key: showTransformShortcuts ? "r" : "",
            symbol: "rotate.left"
        )
        rotateCCW.keyEquivalentModifierMask = showTransformShortcuts ? [.shift] : []
        rotateCCW.isEnabled = !state.isThumbnail
        menu.addItem(rotateCCW)

        let flipH = menuItem(
            CCXL10n.text("Flip Horizontal", zh: "水平翻转"),
            #selector(flipHorizontalFromMenu(_:)),
            key: showTransformShortcuts ? "h" : "",
            symbol: "arrow.left.and.right.righttriangle.left.righttriangle.right"
        )
        flipH.keyEquivalentModifierMask = []
        flipH.state = state.isFlippedHorizontally ? .on : .off
        flipH.isEnabled = !state.isThumbnail
        menu.addItem(flipH)

        let flipV = menuItem(
            CCXL10n.text("Flip Vertical", zh: "垂直翻转"),
            #selector(flipVerticalFromMenu(_:)),
            key: showTransformShortcuts ? "v" : "",
            symbol: "arrow.up.and.down.righttriangle.up.righttriangle.down"
        )
        flipV.keyEquivalentModifierMask = []
        flipV.state = state.isFlippedVertically ? .on : .off
        flipV.isEnabled = !state.isThumbnail
        menu.addItem(flipV)

        let resetAll = menuItem(CCXL10n.text("Reset All Transforms", zh: "重置全部变换"), #selector(resetAllFromMenu(_:)), key: "0", symbol: "arrow.counterclockwise")
        resetAll.keyEquivalentModifierMask = [.command, .shift]
        menu.addItem(resetAll)

        let opacityTitle = CCXL10n.text("Opacity", zh: "不透明度")
        let opacityItem = NSMenuItem(title: opacityTitle, action: nil, keyEquivalent: "")
        opacityItem.image = NSImage(systemSymbolName: "circle.lefthalf.filled", accessibilityDescription: nil)
        let opacityMenu = NSMenu(title: opacityTitle)
        for percent in [100, 80, 60, 40, 20] {
            let item = menuItem("\(percent)%", #selector(setOpacityFromMenu(_:)), tag: percent)
            item.state = abs(state.opacity * 100 - CGFloat(percent)) < 1 ? .on : .off
            opacityMenu.addItem(item)
        }
        opacityItem.submenu = opacityMenu
        menu.addItem(opacityItem)
        menu.addItem(.separator())

        let clickThrough = menuItem(CCXL10n.text("Toggle Click-Through", zh: "鼠标穿透"), #selector(toggleClickThroughFromMenu(_:)), symbol: "cursorarrow.click")
        clickThrough.state = state.isClickThrough ? .on : .off
        menu.addItem(clickThrough)
        let thumbnail = menuItem(CCXL10n.text("Toggle Thumbnail", zh: "缩略图模式"), #selector(toggleThumbnailFromMenu(_:)), symbol: "rectangle.compress.vertical")
        thumbnail.state = state.isThumbnail ? .on : .off
        menu.addItem(thumbnail)
        let showBorder = menuItem(CCXL10n.text("Show Border", zh: "显示边框"), #selector(toggleBorderFromMenu(_:)), symbol: "square")
        showBorder.state = state.showsBorder ? .on : .off
        menu.addItem(showBorder)
        let showShadow = menuItem(CCXL10n.text("Show Shadow", zh: "显示阴影"), #selector(toggleShadowFromMenu(_:)), symbol: "shadow")
        showShadow.state = state.showsShadow ? .on : .off
        menu.addItem(showShadow)
        menu.addItem(.separator())
        menu.addItem(menuItem(CCXL10n.text("Close Pin", zh: "关闭贴图"), #selector(closePin(_:)), key: "w", symbol: "xmark.circle"))
        if canReopenClosedPinProvider?() == true {
            let reopenItem = menuItem(
                CCXL10n.text("Reopen Closed Pin", zh: "恢复刚关闭的贴图"),
                #selector(reopenClosedPinFromMenu(_:)),
                key: "t",
                symbol: "arrow.uturn.backward.circle"
            )
            reopenItem.keyEquivalentModifierMask = [.command, .shift]
            menu.addItem(reopenItem)
        }
        let clickThroughCount = clickThroughCountProvider?() ?? 0
        if clickThroughCount > 0 {
            menu.addItem(menuItem(
                CCXL10n.text("Unlock Click-Through Pins (\(clickThroughCount))", zh: "解除全部穿透 (\(clickThroughCount))"),
                #selector(unlockAllClickThroughPins(_:)),
                symbol: "lock.open"
            ))
        }
        menu.addItem(menuItem(CCXL10n.text("Hide All Pins", zh: "隐藏全部贴图"), #selector(hideAllPins(_:)), symbol: "eye.slash"))
        menu.addItem(menuItem(CCXL10n.text("Close All Pins", zh: "关闭全部贴图"), #selector(closeAllPins(_:)), symbol: "xmark.square"))
        return menu
    }

    private func menuItem(
        _ title: String,
        _ action: Selector,
        key: String = "",
        tag: Int = 0,
        symbol: String? = nil
    ) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.target = self
        item.tag = tag
        if let symbol {
            item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        }
        return item
    }

    func copySelectedRange(from textView: NSTextView) {
        let range = textView.selectedRange()
        guard range.length > 0 else { return }
        let nsText = textView.string as NSString
        guard range.location + range.length <= nsText.length else { return }
        let selected = nsText.substring(with: range)
        if let onCopyText {
            guard onCopyText(selected) else { return }
        } else {
            textView.copy(nil)
        }
        flashHUD(CCXL10n.text("Copied Selection", zh: "已拷贝选中文本"))
    }

    @objc func copyPin(_ sender: Any?) { onCopy?(self) }
    @objc func copyHexColor(_ sender: Any?) { onCopyFormattedColor?(self, .hex) }
    @objc func copyRGBColor(_ sender: Any?) { onCopyFormattedColor?(self, .rgb) }
    @objc func copyHSLColor(_ sender: Any?) { onCopyFormattedColor?(self, .hsl) }
    @objc func recognizeTextFromMenu(_ sender: Any?) { onRecognizeText?(self) }
    @objc func savePin(_ sender: Any?) { onSave?(self) }
    @objc func quickSavePin(_ sender: Any?) { onQuickSave?(self) }
    @objc func duplicatePin(_ sender: Any?) { onDuplicate?(self) }
    @objc func toggleTextSelectionFromMenu(_ sender: Any?) { setTextSelectionActive(!isTextSelectionActive) }
    @objc func copySelectedTextFromMenu(_ sender: Any?) {
        guard let textView = pinView.textSelectionViewForTesting, textView.selectedRange().length > 0 else { return }
        copySelectedRange(from: textView)
    }
    @objc func reopenClosedPinFromMenu(_ sender: Any?) { onReopenClosedPin?() }
    @objc func toggleAnnotationToolbarFromMenu(_ sender: Any?) {
        if isToolbarVisible {
            closeToolbar(commit: true)
        } else {
            if state.isThumbnail {
                toggleThumbnail()
            }
            showAnnotationToolbar()
        }
    }
    @objc func resetZoom(_ sender: Any?) { setZoom(1) }
    @objc func rotate90(_ sender: Any?) { rotateClockwise() }
    @objc func rotate270(_ sender: Any?) { rotateCounterClockwise() }
    @objc func flipHorizontalFromMenu(_ sender: Any?) { toggleFlipHorizontal() }
    @objc func flipVerticalFromMenu(_ sender: Any?) { toggleFlipVertical() }
    @objc func resetAllFromMenu(_ sender: Any?) { resetAllTransforms() }
    @objc func setOpacityFromMenu(_ sender: NSMenuItem) { setOpacity(CGFloat(sender.tag) / 100) }
    @objc func toggleClickThroughFromMenu(_ sender: Any?) { setClickThrough(!state.isClickThrough) }
    @objc func toggleThumbnailFromMenu(_ sender: Any?) { toggleThumbnail() }
    @objc func toggleBorderFromMenu(_ sender: Any?) { setShowsBorder(!state.showsBorder) }
    @objc func toggleShadowFromMenu(_ sender: Any?) { setShowsShadow(!state.showsShadow) }
    @objc func closePin(_ sender: Any?) {
        if isToolbarVisible {
            closeToolbar(commit: true)
        }
        close()
    }
    @objc func unlockAllClickThroughPins(_ sender: Any?) { onUnlockAllClickThrough?() }
    @objc func hideAllPins(_ sender: Any?) { onHideAll?() }
    @objc func closeAllPins(_ sender: Any?) { onCloseAll?() }
}
