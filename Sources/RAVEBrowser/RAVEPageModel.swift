//
//  RAVEPageModel.swift
//  RAVEBrowser
//
//  What `RAVEPageDriver` reports about a page, as plain Codable values: the
//  scripts return JSON strings and these decode them, so nothing here needs
//  WebKit and the whole file builds on every platform, tvOS included.
//
//  The shapes are aimed at a language model as much as at code. An element's
//  `ref` is how a model names it back ("click 12"), and `outline()` is the
//  text form a model reads alongside a marked snapshot.
//

import Foundation
import CoreGraphics

/// The visible part of the page, in CSS pixels.
public struct RAVEPageViewport: Codable, Sendable, Equatable {
    public var width: Double
    public var height: Double
    public var scrollX: Double
    public var scrollY: Double
    public var scrollWidth: Double
    public var scrollHeight: Double
}

public struct RAVEPageInfo: Codable, Sendable, Equatable {
    public var title: String
    public var url: String
    public var readyState: String
    /// `document.visibilityState`: "hidden" is WebKit's own verdict that
    /// nobody can see the page, which is when it throttles timers and stops
    /// animation frames.
    public var visibility: String?
    public var viewport: RAVEPageViewport
    /// Filled in by the driver: whether the main frame is still loading.
    public var isLoading: Bool?
}

/// One thing on the page a user could click or type into.
public struct RAVEPageElement: Codable, Sendable, Equatable {
    /// Valid until the next `elements` call or navigation.
    public var ref: Int
    /// ARIA role, explicit or implied by the tag: link, button, textbox…
    public var role: String
    /// Accessible name, whitespace-collapsed and capped at 100 characters.
    public var name: String
    public var tag: String
    public var href: String?
    public var value: String?
    public var checked: Bool?
    public var disabled: Bool?
    /// Box in viewport CSS pixels at the time of the call — the page's
    /// viewport, also for an element inside an iframe.
    public var x: Double
    public var y: Double
    public var w: Double
    public var h: Double
    /// For an element inside an iframe: the frame's host (`js.stripe.com`).
    public var inFrame: String?
    /// An `<input>`'s `type` (`text`, `password`, `email`…), lowercased. Not in
    /// the outline: it is for a host that has to find one kind of field itself.
    public var inputType: String?

    public init(ref: Int, role: String, name: String, tag: String, href: String? = nil, value: String? = nil,
                checked: Bool? = nil, disabled: Bool? = nil, x: Double, y: Double, w: Double, h: Double,
                inFrame: String? = nil, inputType: String? = nil) {
        self.ref = ref
        self.role = role
        self.name = name
        self.tag = tag
        self.href = href
        self.value = value
        self.checked = checked
        self.disabled = disabled
        self.x = x
        self.y = y
        self.w = w
        self.h = h
        self.inFrame = inFrame
        self.inputType = inputType
    }

    public var frame: CGRect { CGRect(x: x, y: y, width: w, height: h) }

    /// `[12] link "Top post" → https://…`, one line per element.
    public var outlineLine: String {
        var line = "[\(ref)] \(role)"
        if !name.isEmpty { line += " \"\(name)\"" }
        if let value, !value.isEmpty { line += " = \"\(value)\"" }
        if checked == true { line += " (checked)" }
        if disabled == true { line += " (disabled)" }
        if let href, !href.isEmpty, !href.hasPrefix("javascript:") {
            line += " → " + (href.count > 100 ? String(href.prefix(99)) + "…" : href)
        }
        if let inFrame { line += " (in frame \(inFrame))" }
        return line
    }
}

/// One of the page's iframes, as `RAVEPageDriver.frames()` lists it.
public struct RAVEPageFrame: Codable, Sendable, Equatable {
    /// What `evaluate(frame:)` takes.
    public var id: String
    public var url: String
    /// Its content box in the page's viewport, when it could be placed.
    public var x: Double?
    public var y: Double?
    public var w: Double?
    public var h: Double?
    /// Whether any of it is on screen.
    public var visible: Bool
}

public struct RAVEPageElements: Codable, Sendable, Equatable {
    public var viewport: RAVEPageViewport
    public var elements: [RAVEPageElement]
    /// How many qualified before `limit` cut the list.
    public var total: Int
    public var truncated: Bool

    public func element(_ ref: Int) -> RAVEPageElement? { elements.first { $0.ref == ref } }

    /// The list as a model reads it: where the viewport is, then one line
    /// per element in reading order.
    public func outline() -> String {
        let v = viewport
        var lines = ["Viewport \(Int(v.width))×\(Int(v.height)) at y=\(Int(v.scrollY)) of \(Int(v.scrollHeight))"]
        lines += elements.map(\.outlineLine)
        if truncated { lines.append("(\(total - elements.count) more not listed)") }
        return lines.joined(separator: "\n")
    }
}

/// A page's text, through Readability when it finds an article and the
/// page's rendered text otherwise.
public struct RAVEPageReading: Codable, Sendable, Equatable {
    public enum Mode: String, Codable, Sendable {
        /// Readability decided whether there is an article.
        case auto
        /// Readability's article, which ignores whatever overlays the page.
        case reader
        /// `document.body.innerText`: what is rendered, overlays included.
        case page
        /// The main landmark's rendered text (the body's, without one),
        /// leaving out navigation, banners, sidebars, footers and anything
        /// hidden. For app-like pages with no article in them.
        case main
        /// `reader` when Readability's article is most of what `main` says,
        /// `main` otherwise, so a feed or a thread is read whole rather than
        /// as the one card Readability picked. Reports which it used.
        case content
    }

    public var mode: Mode
    public var title: String
    public var byline: String?
    public var excerpt: String?
    public var siteName: String?
    public var url: String
    public var lang: String?
    /// Characters before truncation.
    public var length: Int
    public var truncated: Bool
    /// Paragraphs split by blank lines; headings as `#`, list items as `- `.
    public var text: String
}

/// What a click or a typing action hit, and the page after it settled.
public struct RAVEPageAction: Codable, Sendable, Equatable {
    /// The element acted on, as `role "name"`.
    public var target: String
    /// Set when the action went through a link's URL instead of a click —
    /// a new-window link, which a web view with no UI delegate would drop.
    public var followed: String?
    public var info: RAVEPageInfo?
    /// How many times the document changed between the action and the page
    /// going quiet. An app-like page answers a click by rewriting itself, so
    /// this, not the URL, is what says the click did something.
    public var changes: Int?
    /// `native` (real events, trusted by the page) or `synthetic` (from
    /// script, `isTrusted` false).
    public var via: String?
    /// Why the action went another way than asked, when it did.
    public var note: String?

    public init(target: String, followed: String? = nil, info: RAVEPageInfo? = nil, changes: Int? = nil,
                via: String? = nil, note: String? = nil) {
        self.target = target
        self.followed = followed
        self.info = info
        self.changes = changes
        self.via = via
        self.note = note
    }
}

/// The options a `select` left chosen.
public struct RAVEPageSelection: Codable, Sendable, Equatable {
    public var target: String
    /// Visible texts of the chosen options.
    public var selected: [String]
    public var info: RAVEPageInfo?
    public var changes: Int?
}

public struct RAVEPageCheck: Codable, Sendable, Equatable {
    public var target: String
    public var checked: Bool
    /// False when it already was as asked, and nothing was clicked.
    public var changed: Bool
    public var info: RAVEPageInfo?
    public var via: String?
}

public struct RAVEPageDrag: Codable, Sendable, Equatable {
    public var from: String
    public var to: String?
    /// HTML drag and drop (`draggable`), rather than a pointer drag.
    public var html5: Bool
    /// For HTML drag and drop: whether the target accepted the drop.
    public var dropped: Bool
    public var note: String?
    public var via: String?
    public var info: RAVEPageInfo?
    public var changes: Int?

    public init(from: String, to: String?, html5: Bool, dropped: Bool) {
        self.from = from
        self.to = to
        self.html5 = html5
        self.dropped = dropped
    }
}

public struct RAVEPageUpload: Codable, Sendable, Equatable {
    public var target: String
    /// `input` (a file field took them) or `drop` (dropped on the element).
    public var via: String
    public var count: Int
    /// For a drop: whether the element accepted it.
    public var accepted: Bool?
    public var files: [String]?
    public var info: RAVEPageInfo?
    public var changes: Int?
}

public struct RAVEPageWait: Codable, Sendable, Equatable {
    /// Whether the text appeared (or, waiting for it to go, went).
    public var met: Bool
    /// Milliseconds waited.
    public var waited: Int
    /// The page started unloading during the wait.
    public var leaving: Bool?
}

/// What a script `evaluate` ran produced.
public struct RAVEPageEvaluation: Codable, Sendable, Equatable {
    /// `typeof` the value, with `null`, `array` and `node` told apart.
    public var type: String
    /// The value as JSON (elements described, cycles cut), or nil for
    /// `undefined`. Cut at the length asked for; `truncated` says so.
    public var json: String?
    public var length: Int
    public var truncated: Bool
    /// `expression` or `statements`: how the source was run.
    public var mode: String?
}

/// Where a real press on an element must land, from `RAVEPageScripts.target`.
struct RAVEPageTarget: Decodable {
    var target: String
    /// Viewport CSS pixels.
    var x: Double
    var y: Double
    /// The viewport's size, for converting to the view.
    var width: Double
    var height: Double
    /// What is on top of the element at every point a press could use.
    var covered: String?
    /// The URL a link would open in a new window.
    var newWindow: String?
    var tag: String
    var select: Bool
    var draggable: Bool
}

struct RAVEPageFieldState: Decodable {
    var target: String
    var value: String
}

struct RAVEPageKeysResult: Decodable {
    var target: String
}

struct RAVEPageCheckState: Decodable {
    var target: String
    var checked: Bool
    var disabled: Bool?
}

/// The document going quiet after an action or a load.
public struct RAVEPageQuiet: Codable, Sendable, Equatable {
    public var changes: Int
    /// Milliseconds waited.
    public var waited: Int
    /// False when the page was still changing at the time limit.
    public var settled: Bool
    /// The page started unloading: a navigation began during the wait.
    public var leaving: Bool?
}

public struct RAVEPageScroll: Codable, Sendable, Equatable {
    public var moved: Bool
    /// Whether an inner element scrolled rather than the document.
    public var inner: Bool
    public var scrollY: Double
    public var scrollHeight: Double
    public var clientHeight: Double
    public var atTop: Bool
    public var atBottom: Bool
}

public struct RAVEPageFind: Codable, Sendable, Equatable {
    public var count: Int
    /// The match scrolled into view, or -1 when there are none.
    public var index: Int
    /// Up to ten matches with some text either side.
    public var snippets: [String]
}

/// A picture on the page (`RAVEPageDriver.images`).
public struct RAVEPageImage: Codable, Sendable, Equatable {
    /// Absolute URL, as the page resolved it (`currentSrc` for a `srcset`).
    public var src: String
    /// Its alt text or title (for a share image, the page's title).
    public var alt: String
    /// Natural pixel size; 0 for a share image, which is not loaded.
    public var width: Int
    public var height: Int
    /// Size on the page in CSS pixels; 0 for a share image.
    public var shownWidth: Int
    public var shownHeight: Int
    /// `img` or `meta` (the page's `og:image` / `twitter:image`).
    public var source: String
}

public struct RAVEPageImages: Codable, Sendable, Equatable {
    public var images: [RAVEPageImage]
    /// How many qualified before `limit`.
    public var total: Int
}

public struct RAVEPageOverlays: Codable, Sendable, Equatable {
    /// What was hidden, as `tag.class "text…"`.
    public var hidden: [String]
    /// Whether `overflow: hidden` or a fixed-position body lock was undone.
    public var unlockedScroll: Bool
    /// The button pressed to decline a consent layer, if one offered it.
    public var declined: String?
}

public extension Encodable {
    /// The value as a JSON object, for a debug server's or a tool call's
    /// dictionary-shaped response.
    func raveJSONObject() -> Any {
        guard let data = try? JSONEncoder().encode(self),
              let object = try? JSONSerialization.jsonObject(with: data) else { return [:] as [String: Any] }
        return object
    }
}
