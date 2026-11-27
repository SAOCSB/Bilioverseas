import XCTest
@testable import BiliCore

final class ClipboardLinkTests: XCTestCase {
    func testOffersTheLinksTheAppHasScreensFor() {
        XCTAssertEqual(ClipboardLink.target(in: "https://www.bilibili.com/video/BV1GJ411x7h7/?share_source=copy_web"),
                       .video(.bvid("BV1GJ411x7h7")))
        // Share text from the official app: the title, then the short link.
        XCTAssertEqual(ClipboardLink.target(in: "【标题-哔哩哔哩】 https://b23.tv/AbCd123"),
                       .shortLink(URL(string: "https://b23.tv/AbCd123")!))
        XCTAssertEqual(ClipboardLink.target(in: "https://space.bilibili.com/2"), .user(mid: 2))
        XCTAssertEqual(ClipboardLink.target(in: "https://live.bilibili.com/21852?from=share"), .live(roomId: 21852))
        XCTAssertEqual(ClipboardLink.target(in: "https://www.bilibili.com/bangumi/play/ep475900"),
                       .video(VideoRef(epId: 475900)))
        XCTAssertEqual(ClipboardLink.target(in: "https://www.bilibili.com/read/cv123"),
                       .web(URL(string: "https://www.bilibili.com/read/cv123")!))
    }

    func testLeavesOtherTextAlone() {
        XCTAssertNil(ClipboardLink.target(in: "明天记得买牛奶"))
        XCTAssertNil(ClipboardLink.target(in: "https://www.youtube.com/watch?v=abc"))
        // The site alone opens nothing in particular.
        XCTAssertNil(ClipboardLink.target(in: "https://www.bilibili.com/"))
        XCTAssertNil(ClipboardLink.target(in: "bilibili.com"))
        // A bare id is a keyword for the search field, not a link.
        XCTAssertNil(ClipboardLink.target(in: "BV1GJ411x7h7"))
        XCTAssertNil(ClipboardLink.target(in: "av170001"))
        // The QR login copies its own sign-in link; it is not offered back, whoever copied it.
        XCTAssertNil(ClipboardLink.target(in: "https://passport.bilibili.com/h5-app/passport/login/scan?navhide=1&qrcode_key=abc"))
        // An API address is no page.
        XCTAssertNil(ClipboardLink.target(in: "https://api.bilibili.com/x/web-interface/view?bvid=BV1GJ411x7h7"))
        XCTAssertNil(ClipboardLink.target(in: "https://api.live.bilibili.com/room/v1/Room/get_info?room_id=1"))
        // A text with a sign-in link in it is left alone, whatever else it holds.
        XCTAssertNil(ClipboardLink.target(in: "https://www.bilibili.com/video/BV1GJ411x7h7 https://passport.bilibili.com/login"))
        XCTAssertNil(ClipboardLink.target(in: "https://passport.bilibili.com/login https://www.bilibili.com/video/BV1GJ411x7h7"))
        // A long text is not searched for links.
        XCTAssertNil(ClipboardLink.target(in: String(repeating: "长", count: ClipboardLink.maxLength) + " https://b23.tv/AbCd123"))
    }

    func testTheSameLinkIsAskedAboutOnce() {
        let a = ClipboardLink.target(in: "【一个标题】 https://www.bilibili.com/video/BV1GJ411x7h7?t=30")
        let b = ClipboardLink.target(in: "https://m.bilibili.com/video/BV1GJ411x7h7")
        XCTAssertNotNil(a)
        XCTAssertEqual(a.map(ClipboardLink.key), b.map(ClipboardLink.key))
        let other = ClipboardLink.target(in: "https://www.bilibili.com/video/BV1xx411c7mD")
        XCTAssertNotEqual(a.map(ClipboardLink.key), other.map(ClipboardLink.key))
        XCTAssertNotEqual(ClipboardLink.key(of: .user(mid: 2)), ClipboardLink.key(of: .live(roomId: 2)))
    }

    func testQuestionShowsTheShareTextTitle() {
        let text = "【【官方 MV】Never Gonna Give You Up-哔哩哔哩】 https://b23.tv/AbCd123"
        XCTAssertEqual(ClipboardLink.title(in: text), "【官方 MV】Never Gonna Give You Up")
        XCTAssertEqual(ClipboardLink.title(in: "【一个标题-哔哩哔哩】 https://b23.tv/AbCd123"), "一个标题")
        XCTAssertNil(ClipboardLink.title(in: "https://b23.tv/AbCd123"))
        XCTAssertNil(ClipboardLink.title(in: "【】 https://b23.tv/AbCd123"))
        // Not share text: brackets somewhere in a sentence are no title.
        XCTAssertNil(ClipboardLink.title(in: "看看这个 https://b23.tv/AbCd123 【好看】"))
        let target = ClipboardLink.target(in: "【一个标题-哔哩哔哩】 https://b23.tv/AbCd123")!
        XCTAssertEqual(ClipboardLink.message(for: target, text: "【一个标题-哔哩哔哩】 https://b23.tv/AbCd123"),
                       "一个标题\nb23.tv/AbCd123")
        XCTAssertEqual(ClipboardLink.message(for: .live(roomId: 21852), text: "https://live.bilibili.com/21852"),
                       "直播间 21852")
        XCTAssertEqual(ClipboardLink.title(in: "【" + String(repeating: "长", count: 80) + "】")?.count, 61)
    }

    func testSummarySaysWhatWouldOpen() {
        XCTAssertEqual(ClipboardLink.summary(of: .video(.bvid("BV1GJ411x7h7"))), "视频 BV1GJ411x7h7")
        XCTAssertEqual(ClipboardLink.summary(of: .video(.aid(170001))), "视频 av170001")
        XCTAssertEqual(ClipboardLink.summary(of: .video(VideoRef(epId: 475900))), "番剧 ep475900")
        XCTAssertEqual(ClipboardLink.summary(of: .live(roomId: 21852)), "直播间 21852")
        XCTAssertEqual(ClipboardLink.summary(of: .shortLink(URL(string: "https://b23.tv/AbCd123")!)), "b23.tv/AbCd123")
        let long = URL(string: "https://www.bilibili.com/blackboard/" + String(repeating: "a", count: 80))!
        XCTAssertEqual(ClipboardLink.summary(of: .web(long)).count, 61)
    }
}
