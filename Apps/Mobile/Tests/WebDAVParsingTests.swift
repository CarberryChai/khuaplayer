import Foundation
import XCTest
@testable import KhuaMobile

final class WebDAVParsingTests: XCTestCase {
    func testParsePropfindXMLSkipsSelfAndDecodesEntries() throws {
        let xml = """
        <?xml version="1.0" encoding="utf-8"?>
        <D:multistatus xmlns:D="DAV:">
          <D:response>
            <D:href>/dav/Movies/</D:href>
            <D:propstat>
              <D:prop>
                <D:resourcetype><D:collection/></D:resourcetype>
              </D:prop>
              <D:status>HTTP/1.1 200 OK</D:status>
            </D:propstat>
          </D:response>
          <D:response>
            <D:href>/dav/Movies/Sci%20Fi/</D:href>
            <D:propstat>
              <D:prop>
                <D:displayname>Sci Fi</D:displayname>
                <D:resourcetype><D:collection/></D:resourcetype>
              </D:prop>
            </D:propstat>
          </D:response>
          <D:response>
            <D:href>/dav/Movies/Sample%20Clip.mkv</D:href>
            <D:propstat>
              <D:prop>
                <D:displayname>Sample Clip.mkv</D:displayname>
                <D:getcontentlength>1048576</D:getcontentlength>
                <D:getlastmodified>Wed, 21 Oct 2015 07:28:00 GMT</D:getlastmodified>
                <D:resourcetype/>
              </D:prop>
            </D:propstat>
          </D:response>
          <D:response>
            <D:href>/dav/Movies/notes.txt</D:href>
            <D:propstat>
              <D:prop>
                <D:getcontentlength>128</D:getcontentlength>
                <D:resourcetype/>
              </D:prop>
            </D:propstat>
          </D:response>
        </D:multistatus>
        """

        let baseURL = try XCTUnwrap(URL(string: "http://nas.local/dav/Movies/"))
        let entries = try WebDAVDirectoryClient.parsePropfindXML(Data(xml.utf8), baseURL: baseURL)

        XCTAssertEqual(entries.count, 3)
        // Directories sort ahead of files.
        XCTAssertTrue(entries[0].isDirectory)
        XCTAssertEqual(entries[0].name, "Sci Fi")
        XCTAssertTrue(entries[0].url?.absoluteString.hasSuffix("/") == true)

        XCTAssertFalse(entries[1].isDirectory)
        XCTAssertEqual(entries[1].name, "notes.txt")
        XCTAssertFalse(entries[1].isMediaFile)

        XCTAssertFalse(entries[2].isDirectory)
        XCTAssertEqual(entries[2].name, "Sample Clip.mkv")
        XCTAssertEqual(entries[2].size, 1_048_576)
        XCTAssertTrue(entries[2].isMediaFile)
        XCTAssertNotNil(entries[2].modifiedDate)
    }
}
