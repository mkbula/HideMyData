import AppKit
import CoreText
import Foundation
import PDFKit

/// Forms drawn for the tests, with a list of what must be hidden and what must stay readable.
///
/// Everything here is invented. SSNs use the 987-65-432x block that is reserved for samples, EINs the
/// unassigned 00 prefix, the routing number the unassigned 99 prefix, and phones 555-01xx.
/// Never paste values from a real document here.
struct DummyDocument {
    struct Item {
        let page: Int
        let kind: String
        let text: String
        let hide: Bool
        /// In PDF points, for the page without rotation.
        let rect: CGRect
    }

    let name: String
    let data: Data
    let items: [Item]
}

// MARK: - Invented identity

private let taxpayer = "Jordan Q Testerly"
private let spouse = "Casey R Testerly"
private let childA = "Robin Testerly"
private let childB = "Avery Testerly"
private let preparer = "Morgan Fakename"
private let street = "1200 Example Avenue Apt 4B"
private let ssnTaxpayer = "987654320"
private let ssnSpouse = "987654321"
private let ssnChildA = "987654322"
private let ssnChildB = "987654323"
private let ssnProvider = "987654324"
private let einEmployer = "001234567"
private let einFirm = "007654321"
private let routing = "990000017"
private let account = "004455667788"
private let ptin = "P00000017"
private let license = "S12345678"
private let email = "jordan.testerly@example.com"

private func dashed(_ s: String) -> String { "\(s.prefix(3))-\(s.dropFirst(3).prefix(2))-\(s.suffix(4))" }
private func spaced(_ s: String) -> String { "\(s.prefix(3)) \(s.dropFirst(3).prefix(2)) \(s.suffix(4))" }
private func ein(_ s: String) -> String { "\(s.prefix(2))-\(s.dropFirst(2))" }

// MARK: - Drawing

private final class Canvas {
    static let size = CGSize(width: 612, height: 792)
    let data = NSMutableData()
    let ctx: CGContext
    var items: [DummyDocument.Item] = []
    var pageIndex = -1

    init() {
        var box = CGRect(origin: .zero, size: Self.size)
        ctx = CGContext(consumer: CGDataConsumer(data: data)!, mediaBox: &box, nil)!
    }

    func page(_ title: String, _ subtitle: String = "", _ body: () -> Void) {
        pageIndex += 1
        ctx.beginPDFPage(nil)
        text(title, x: 5, y: 5, size: 14, bold: true)
        if !subtitle.isEmpty { text(subtitle, x: 30, y: 5, size: 9) }
        body()
        text("DUMMY TEST PAGE - NOT A REAL FORM", x: 34, y: 98, size: 7)
        ctx.endPDFPage()
    }

    func finish() -> Data { ctx.closePDF(); return data as Data }

    /// x and y are percentages of the page measured from the top left.
    @discardableResult
    func text(_ s: String, x: Double, y: Double, size: CGFloat = 7, bold: Bool = false, mono: Bool = false) -> CGRect {
        let name = mono ? "Courier" : (bold ? "Helvetica-Bold" : "Helvetica")
        let font = CTFontCreateWithName(name as CFString, size, nil)
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: s, attributes: [.font: font]))
        let origin = CGPoint(x: Self.size.width * x / 100, y: Self.size.height * (1 - y / 100))
        ctx.textPosition = origin
        CTLineDraw(line, ctx)
        let width = CTLineGetTypographicBounds(line, nil, nil, nil)
        return CGRect(x: origin.x, y: origin.y, width: width, height: size * 0.7)
    }

    func hide(_ kind: String, _ s: String, x: Double, y: Double, size: CGFloat = 10, mono: Bool = false) {
        note(kind, s, true, text(s, x: x, y: y, size: size, mono: mono))
    }

    func keep(_ kind: String, _ s: String, x: Double, y: Double, size: CGFloat = 9) {
        note(kind, s, false, text(s, x: x, y: y, size: size))
    }

    /// One digit per printed box, the way many printed forms ask for an SSN.
    func boxed(_ kind: String, _ s: String, x: Double, y: Double) {
        let pitch: CGFloat = 14
        let left = Self.size.width * x / 100
        let base = Self.size.height * (1 - y / 100)
        ctx.setLineWidth(0.5)
        for (i, ch) in s.enumerated() {
            let cx = left + CGFloat(i) * pitch
            ctx.stroke(CGRect(x: cx, y: base - 4, width: pitch, height: 15))
            text(String(ch), x: Double((cx + 4) / Self.size.width * 100), y: y, size: 10)
        }
        note(kind, s, true, CGRect(x: left + 4, y: base, width: CGFloat(s.count) * pitch - 8, height: 7))
    }

    func rule(y: Double) {
        let py = Self.size.height * (1 - y / 100)
        ctx.setLineWidth(0.4)
        ctx.move(to: CGPoint(x: 30, y: py)); ctx.addLine(to: CGPoint(x: 582, y: py)); ctx.strokePath()
    }

    private func note(_ kind: String, _ s: String, _ hide: Bool, _ r: CGRect) {
        items.append(DummyDocument.Item(page: pageIndex, kind: kind, text: s, hide: hide, rect: r))
    }

    /// Dense numbered lines, so a page is as full as a real one and the model must read all of it.
    func lines(from start: Int, count: Int, y: Double, step: Double = 1.7) {
        let phrases = [
            "Enter the amount from the worksheet in the instructions for this line",
            "Add the lines above and enter the total here and on the summary page",
            "Subtract the second amount from the first. If zero or less, enter zero",
            "Multiply the result by the percentage shown in the table for this period",
            "Other adjustments. Attach a statement if more space is needed",
            "Amount carried forward from the last period, if any"
        ]
        for i in 0..<count {
            let row = y + Double(i) * step
            text("\(start + i)  \(phrases[(start + i) % phrases.count])", x: 5, y: row, size: 6.5)
            let amount = NumberFormatter.localizedString(from: NSNumber(value: 1_000 + (start + i) * 737), number: .decimal) + "."
            if i % 6 == 0 { keep("amount", amount, x: 86, y: row, size: 8) } else { text(amount, x: 86, y: row, size: 8) }
        }
    }
}

private func header(_ c: Canvas, ssn: String, label: String = "Your social security number") {
    c.text("Name(s) shown on form", x: 5, y: 11.3)
    c.hide("name", "\(taxpayer) & \(spouse)", x: 5, y: 13)
    c.text(label, x: 73, y: 11.3)
    c.hide("ssn", ssn, x: 76, y: 13)
    c.rule(y: 14)
}

private func addressBlock(_ c: Canvas, y: Double) {
    c.text("Home address (number and street) and apartment number", x: 5, y: y)
    c.hide("address", street, x: 5, y: y + 1.6)
    c.text("City, town or post office", x: 5, y: y + 3.2)
    c.hide("address", "Sampletown", x: 5, y: y + 4.8)
    c.text("State", x: 52, y: y + 3.2); c.text("TX", x: 52, y: y + 4.8, size: 10)
    c.text("ZIP code", x: 65, y: y + 3.2)
    c.hide("zip", "75001-0199", x: 65, y: y + 4.8)
}

// MARK: - Forms

private func application() -> Canvas {
    let c = Canvas()
    c.page("Form A", "Dummy Application") {
        c.text("Your first name and middle initial        Last name", x: 5, y: 11.4)
        c.hide("name", taxpayer, x: 5, y: 13)
        c.text("Your social security number", x: 76, y: 11.4)
        c.hide("ssn", spaced(ssnTaxpayer), x: 77, y: 13)
        c.text("Spouse's first name and middle initial", x: 5, y: 14.5)
        c.hide("name", spouse, x: 5, y: 16.1)
        c.text("Spouse's social security number", x: 76, y: 14.5)
        c.hide("ssn", spaced(ssnSpouse), x: 77, y: 16.1)
        addressBlock(c, y: 18)
        c.rule(y: 24)
        c.lines(from: 1, count: 7, y: 26)
        c.text("Household members", x: 5, y: 38.7, bold: true)
        c.text("(1) Name", x: 20, y: 40.5); c.text("(2) Social security number", x: 45, y: 40.5); c.text("(3) Relationship", x: 72, y: 40.5)
        c.hide("name", childA, x: 20, y: 42.4); c.hide("ssn", spaced(ssnChildA), x: 46, y: 42.4); c.text("Child", x: 72, y: 42.4, size: 9)
        c.hide("name", childB, x: 20, y: 44.4); c.hide("ssn", spaced(ssnChildB), x: 46, y: 44.4); c.text("Child", x: 72, y: 44.4, size: 9)
        c.rule(y: 46)
        c.lines(from: 8, count: 27, y: 48)
        c.keep("form-code", "Form A (2099)", x: 80, y: 97)
    }
    c.page("Form A", "Page 2") {
        c.lines(from: 35, count: 31, y: 9)
        c.text("35b  Routing number", x: 5, y: 65); c.hide("routing", routing, x: 24, y: 65)
        c.text("c Type:  Checking   Savings", x: 52, y: 65)
        c.text("35d  Account number", x: 5, y: 67); c.hide("account", account, x: 24, y: 67)
        c.rule(y: 69)
        c.text("Your occupation", x: 40, y: 72); c.text("Analyst", x: 40, y: 73.7, size: 9)
        c.text("Identity Protection PIN", x: 72, y: 72); c.hide("pin", "482913", x: 74, y: 73.7)
        c.text("Phone no.", x: 5, y: 77); c.hide("phone", "202-555-0147", x: 14, y: 77)
        c.text("Email address", x: 40, y: 77); c.hide("email", email, x: 50, y: 77)
        c.rule(y: 80)
        c.text("Preparer's name", x: 5, y: 82); c.hide("name", preparer, x: 5, y: 83.7)
        c.text("PTIN", x: 74, y: 82); c.hide("ptin", ptin, x: 74, y: 83.7)
        c.text("Firm's name  Placeholder LLC", x: 5, y: 87)
        c.text("Phone no.", x: 74, y: 87); c.hide("phone", "(202) 555-0162", x: 81, y: 87)
        c.text("Firm's EIN", x: 74, y: 90); c.hide("ein", ein(einFirm), x: 81, y: 90)
    }
    c.page("Form A", "Page 3") {
        header(c, ssn: dashed(ssnTaxpayer))
        c.lines(from: 1, count: 46, y: 16.5)
    }
    c.page("Form A", "Page 4 - Payments") {
        header(c, ssn: spaced(ssnTaxpayer))
        c.lines(from: 1, count: 4, y: 16.5)
        c.text("(a) Provider's name", x: 5, y: 26); c.text("(c) Identifying number (SSN or EIN)", x: 51, y: 26); c.text("(d) Amount paid", x: 82, y: 26)
        c.text("Placeholder Services", x: 5, y: 28, size: 9); c.hide("ein", ein(einEmployer), x: 53, y: 28); c.keep("amount", "4,202.", x: 86, y: 28)
        c.text("(a) Person's name", x: 5, y: 51); c.text("(b) Social security number", x: 51, y: 51)
        c.hide("name", childA, x: 5, y: 53); c.hide("ssn", spaced(ssnChildA), x: 53, y: 53)
        c.lines(from: 5, count: 12, y: 56)
        for i in 0..<5 {
            let low = 15 + i * 2
            c.keep("income-range", "\(low),000-\(low + 2),000", x: 11, y: 79 + Double(i) * 1.6, size: 8)
        }
    }
    c.page("Form A", "Page 5 - Items") {
        header(c, ssn: ssnTaxpayer)
        c.text("(a) Item", x: 5, y: 17); c.text("(b) Acquired", x: 35, y: 17); c.text("(d) Value", x: 60, y: 17); c.text("(e) Cost", x: 80, y: 17)
        for i in 0..<40 {
            let y = 19 + Double(i) * 1.85
            // Item numbers can be nine digits too. Without a label they are not an SSN.
            c.keep("item-id", "\(20 + i) Lot \(313_370_000 + i * 1_117)", x: 5, y: y, size: 8)
            c.text("0\(1 + i % 9)/1\(i % 9)/99", x: 35, y: y, size: 8)
            c.text("\(2 + i % 7),\(100 + i * 13).", x: 60, y: y, size: 8)
            c.text("\(1 + i % 5),\(200 + i * 11).", x: 80, y: y, size: 8)
        }
    }
    return c
}

private func registration() -> Canvas {
    let c = Canvas()
    c.page("Form B", "Dummy Registration") {
        c.text("Your Social Security Number (required)", x: 5, y: 16.2); c.hide("ssn", ssnTaxpayer, x: 6, y: 17.9, size: 11, mono: true)
        c.text("Spouse's SSN (if any)", x: 5, y: 20.8); c.hide("ssn", ssnSpouse, x: 6, y: 22.4, size: 11, mono: true)
        c.text("Last name, first name, initial", x: 32, y: 16.2); c.hide("name", "Testerly Jordan Q & Casey R", x: 32, y: 17.9)
        addressBlock(c, y: 25)
        c.text("Driver's License Number (voluntary)", x: 32, y: 33.2); c.hide("license", license, x: 32, y: 34.9)
        c.lines(from: 1, count: 18, y: 38)
        c.text("7a. Account type (C for checking, S for savings)", x: 5, y: 72.2); c.text("C", x: 50, y: 72.2, size: 9)
        c.text("7b. Routing number", x: 5, y: 75.3); c.hide("routing", routing, x: 50, y: 75.3)
        c.text("7c. Account number", x: 5, y: 76.8); c.hide("account", account, x: 50, y: 76.8)
        c.lines(from: 19, count: 8, y: 80)
        c.keep("barcode", "990129990010", x: 11, y: 95)
    }
    c.page("Form B", "Page 2") {
        c.text("Your Social Security Number", x: 39, y: 10.2); c.hide("ssn", ssnTaxpayer, x: 40, y: 11.8, size: 11, mono: true)
        c.text("Name(s) as shown on form", x: 5, y: 10.2); c.hide("name", taxpayer, x: 5, y: 11.8)
        c.lines(from: 27, count: 18, y: 15)
        c.text("15. Household. Last name, first name", x: 5, y: 57); c.text("Social Security Number", x: 52, y: 57); c.text("Birth Year", x: 75, y: 57)
        c.hide("name", childA, x: 5, y: 59); c.hide("ssn", ssnChildA, x: 52, y: 59, size: 11, mono: true); c.text("2091", x: 75, y: 59, size: 9)
        c.hide("name", childB, x: 5, y: 61); c.hide("ssn", ssnChildB, x: 52, y: 61, size: 11, mono: true); c.text("2093", x: 75, y: 61, size: 9)
        c.lines(from: 45, count: 14, y: 65)
        c.text("Paid preparer", x: 5, y: 90); c.hide("name", preparer, x: 5, y: 91.6)
        c.text("Federal Identification Number", x: 49, y: 90); c.hide("ptin", ptin, x: 49, y: 91.6)
        c.text("Firm's Federal Employer Identification Number", x: 49, y: 93.5); c.hide("ein", einFirm, x: 49, y: 95.1)
    }
    return c
}

private func enrollment() -> Canvas {
    let c = Canvas()
    let footer = { (n: Int) in c.keep("barcode", "99900\(n)990094", x: 11, y: 95.5) }
    c.page("Form C", "Dummy Enrollment") {
        c.text("Your first name and last name", x: 5, y: 14); c.hide("name", taxpayer, x: 5, y: 15.6)
        c.text("Your date of birth (mmddyyyy)", x: 57, y: 14); c.hide("dob", "03141979", x: 58, y: 15.6)
        c.text("Your social security number", x: 77, y: 14); c.hide("ssn", ssnTaxpayer, x: 78, y: 15.6)
        c.text("Spouse's first name and last name", x: 5, y: 17); c.hide("name", spouse, x: 5, y: 18.6)
        c.text("Spouse's date of birth (mmddyyyy)", x: 57, y: 17); c.hide("dob", "09261981", x: 58, y: 18.6)
        c.text("Spouse's social security number", x: 77, y: 17); c.hide("ssn", ssnSpouse, x: 78, y: 18.6)
        addressBlock(c, y: 21)
        c.lines(from: 1, count: 27, y: 28)
        c.text("Household information", x: 5, y: 75, bold: true)
        c.text("First name and last name", x: 5, y: 77); c.text("Relationship", x: 42, y: 77); c.text("Social security number", x: 60, y: 77); c.text("Date of birth", x: 82, y: 77)
        c.hide("name", childA, x: 5, y: 79); c.hide("ssn", ssnChildA, x: 61, y: 79); c.hide("dob", "05052091", x: 82, y: 79)
        c.hide("name", childB, x: 5, y: 81); c.hide("ssn", ssnChildB, x: 61, y: 81); c.hide("dob", "11122093", x: 82, y: 81)
        footer(1)
    }
    c.page("Form C", "Page 2") {
        c.text("Enter your social security number", x: 26, y: 7); c.hide("ssn", ssnTaxpayer, x: 48, y: 7)
        c.lines(from: 28, count: 28, y: 10)
        c.text("7a Account type:   Personal checking   or   Personal savings", x: 9, y: 59)
        c.text("7b Routing number", x: 9, y: 62); c.hide("routing", routing, x: 24, y: 62)
        c.text("7c Account number", x: 44, y: 62); c.hide("account", account, x: 58, y: 62)
        c.text("Designee's phone number", x: 54, y: 68.7); c.hide("phone", "202 555-0138", x: 54, y: 70.4)
        c.text("Personal identification number (PIN)", x: 78, y: 68.7); c.hide("pin", "48291", x: 80, y: 70.4)
        c.text("Preparer's PTIN or SSN", x: 39, y: 78); c.hide("ptin", ptin, x: 39, y: 79.6)
        c.text("Employer identification number", x: 39, y: 81); c.hide("ein", einFirm, x: 39, y: 82.6)
        c.text("Daytime phone number", x: 74, y: 82.6); c.hide("phone", "2025550147", x: 74, y: 84.2)
        footer(4)
    }
    c.page("Form C", "Page 3 - Payments") {
        c.text("Name(s) as shown on form", x: 5, y: 12.9); c.hide("name", taxpayer, x: 5, y: 14.8)
        c.text("Your social security number", x: 72, y: 12.9); c.hide("ssn", ssnTaxpayer, x: 75, y: 14.8)
        c.lines(from: 1, count: 3, y: 17)
        c.text("A - Provider's name", x: 5, y: 22); c.text("C - Identifying number (SSN or EIN)   D - Amount paid", x: 60, y: 22)
        c.text("Pat Sampleton", x: 5, y: 24, size: 9); c.hide("ssn", ssnProvider, x: 63, y: 24); c.keep("amount", "3120.00", x: 85, y: 24)
        c.text("Placeholder Services", x: 5, y: 26, size: 9); c.hide("ein", einEmployer, x: 63, y: 26); c.keep("amount", "4202.00", x: 85, y: 26)
        c.lines(from: 4, count: 5, y: 29)
        c.text("First name and last name", x: 5, y: 40.5); c.text("Social security number", x: 68, y: 40.5); c.text("Date of birth", x: 86, y: 40.5)
        c.hide("name", childA, x: 5, y: 42.4); c.hide("ssn", ssnChildA, x: 69, y: 42.4); c.hide("dob", "05052091", x: 86, y: 42.4)
        c.lines(from: 9, count: 28, y: 45)
        footer(3)
    }
    c.page("Form C", "Page 4 - Employers") {
        for (top, ssn) in [(14.0, ssnTaxpayer), (53.4, ssnSpouse)] {
            c.text("Box a Employee's social security number", x: 5, y: top + 1.2); c.hide("ssn", ssn, x: 11, y: top + 3.8)
            c.text("Box b Employer identification number (EIN)", x: 5, y: top + 5.2); c.hide("ein", einEmployer, x: 11, y: top + 6.8)
            c.text("Box c Employer's name", x: 35, y: top + 1.2); c.text("Placeholder Industries Inc", x: 35, y: top + 3, size: 9)
            c.lines(from: 1, count: 15, y: top + 10)
        }
        footer(2)
    }
    return c
}

private func boxedForm() -> Canvas {
    let c = Canvas()
    c.page("Form D", "Dummy Boxed Form") {
        c.keep("barcode", "9900110056", x: 44, y: 7, size: 11)
        c.text("Your Social Security Number", x: 5, y: 11); c.boxed("ssn", ssnTaxpayer, x: 5, y: 13.6)
        c.text("Spouse's Social Security Number", x: 45, y: 11); c.boxed("ssn", ssnSpouse, x: 45, y: 13.6)
        c.text("Last name, first name", x: 5, y: 17); c.hide("name", taxpayer, x: 5, y: 18.6)
        addressBlock(c, y: 21)
        c.text("Daytime telephone number", x: 72, y: 17); c.hide("phone", "202-555-0147", x: 72, y: 18.6)
        c.lines(from: 1, count: 36, y: 30)
        c.keep("barcode", "9900110056", x: 24, y: 95.5, size: 11)
    }
    c.page("Form D", "Page 2") {
        c.keep("barcode", "9900210054", x: 44, y: 7, size: 11)
        c.text("Social Security Number (shown first)", x: 5, y: 9); c.hide("ssn", dashed(ssnTaxpayer), x: 35, y: 9)
        c.lines(from: 37, count: 36, y: 13)
        c.text("Name of dependent", x: 5, y: 78); c.text("SSN", x: 60, y: 78)
        c.hide("name", childA, x: 5, y: 80); c.hide("ssn", dashed(ssnChildA), x: 58, y: 80)
        c.text("Preparer's PTIN", x: 60, y: 86); c.hide("ptin", ptin, x: 60, y: 87.6)
        c.text("Firm FEIN", x: 80, y: 86); c.hide("ein", einFirm, x: 80, y: 87.6)
        c.text("Direct deposit: routing number", x: 5, y: 86); c.hide("routing", routing, x: 30, y: 86)
        c.text("Direct deposit: account number", x: 5, y: 88); c.hide("account", account, x: 30, y: 88)
    }
    return c
}

/// One ordinary page that shows the common cases side by side. Used for before/after pictures.
private func overview() -> Canvas {
    let c = Canvas()
    c.page("Membership form", "Dummy document, every value is invented") {
        c.text("First name and last name", x: 5, y: 11); c.hide("name", taxpayer, x: 5, y: 12.8)
        c.text("Social security number", x: 45, y: 11); c.hide("ssn", spaced(ssnTaxpayer), x: 45, y: 12.8)
        c.text("Date of birth", x: 75, y: 11); c.hide("dob", "03/14/1979", x: 75, y: 12.8)
        c.text("Spouse's first name and last name", x: 5, y: 15.5); c.hide("name", spouse, x: 5, y: 17.3)
        c.text("Spouse's social security number", x: 45, y: 15.5); c.hide("ssn", ssnSpouse, x: 45, y: 17.3)
        c.text("Phone", x: 75, y: 15.5); c.hide("phone", "(202) 555-0147", x: 75, y: 17.3)
        addressBlock(c, y: 20)
        c.rule(y: 26.5)
        c.lines(from: 1, count: 28, y: 29)
        c.rule(y: 77)
        c.text("Routing number", x: 5, y: 79); c.hide("routing", routing, x: 5, y: 80.8)
        c.text("Account number", x: 30, y: 79); c.hide("account", account, x: 30, y: 80.8)
        c.text("Employer identification number", x: 60, y: 79); c.hide("ein", ein(einEmployer), x: 60, y: 80.8)
        c.text("Social security number, one digit per box", x: 5, y: 84); c.boxed("ssn", ssnTaxpayer, x: 5, y: 86.8)
        c.text("SSN on file:", x: 5, y: 91, size: 10); c.hide("ssn", ssnTaxpayer, x: 15, y: 91)
        c.text("Name(s) shown on form", x: 45, y: 89.2); c.hide("name", "\(taxpayer) & \(spouse)", x: 45, y: 91)
    }
    return c
}

// MARK: - Variants

/// Image-only copy at 200 dpi with JPEG compression, like a real scan.
private func scanned(_ data: Data) -> Data {
    let doc = PDFDocument(data: data)!
    let out = NSMutableData()
    var box = CGRect(origin: .zero, size: Canvas.size)
    let pdf = CGContext(consumer: CGDataConsumer(data: out)!, mediaBox: &box, nil)!
    let scale: CGFloat = 200.0 / 72.0
    for i in 0..<doc.pageCount {
        let ctx = CGContext(data: nil, width: Int(box.width * scale), height: Int(box.height * scale), bitsPerComponent: 8,
                            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        ctx.setFillColor(CGColor(gray: 0.985, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: ctx.width, height: ctx.height))
        ctx.scaleBy(x: scale, y: scale)
        doc.page(at: i)!.draw(with: .mediaBox, to: ctx)
        let jpeg = NSBitmapImageRep(cgImage: ctx.makeImage()!).representation(using: .jpeg, properties: [.compressionFactor: 0.6])!
        let image = CGImage(jpegDataProviderSource: CGDataProvider(data: jpeg as CFData)!, decode: nil, shouldInterpolate: true, intent: .defaultIntent)!
        pdf.beginPDFPage(nil)
        pdf.draw(image, in: box)
        pdf.endPDFPage()
    }
    pdf.closePDF()
    return out as Data
}

/// Values live in fillable fields, which PDFKit leaves out of the page's text.
private func formFields() -> DummyDocument {
    let c = Canvas()
    struct Field { let kind: String, label: String, value: String, x: Double, y: Double }
    let fields: [Field] = [
        Field(kind: "name", label: "Your first name and last name", value: taxpayer, x: 5, y: 13),
        Field(kind: "ssn", label: "Your social security number", value: ssnTaxpayer, x: 74, y: 13),
        Field(kind: "name", label: "Spouse's first name and last name", value: spouse, x: 5, y: 17),
        Field(kind: "ssn", label: "Spouse's social security number", value: spaced(ssnSpouse), x: 74, y: 17),
        Field(kind: "routing", label: "Routing number", value: routing, x: 5, y: 60),
        Field(kind: "account", label: "Account number", value: account, x: 40, y: 60)
    ]
    c.page("Form F", "Dummy Fillable Form") {
        for f in fields { c.text(f.label, x: f.x, y: f.y - 2) }
        c.lines(from: 1, count: 20, y: 21)
        c.lines(from: 21, count: 14, y: 65)
    }
    var items = c.items
    let doc = PDFDocument(data: c.finish())!
    let page = doc.page(at: 0)!
    for f in fields {
        let box = CGRect(x: 612 * f.x / 100, y: 792 * (1 - f.y / 100) - 4, width: 150, height: 15)
        let field = PDFAnnotation(bounds: box, forType: .widget, withProperties: nil)
        field.widgetFieldType = .text
        field.fieldName = f.label
        field.font = NSFont(name: "Helvetica", size: 10)
        field.widgetStringValue = f.value
        page.addAnnotation(field)
        let width = (f.value as NSString).size(withAttributes: [.font: NSFont(name: "Helvetica", size: 10)!]).width
        items.append(DummyDocument.Item(page: 0, kind: f.kind, text: f.value, hide: true, rect: CGRect(x: box.minX + 3, y: box.minY + 4, width: width - 2, height: 6)))
    }
    return DummyDocument(name: "form-fields", data: doc.dataRepresentation()!, items: items)
}

/// The same pages, marked as rotated.
private func rotated(_ data: Data, _ angles: [Int]) -> Data {
    let doc = PDFDocument(data: data)!
    for (index, angle) in angles.enumerated() { doc.page(at: index)!.rotation = angle }
    return doc.dataRepresentation()!
}

extension DummyDocument {
    static let all: [DummyDocument] = {
        var documents: [DummyDocument] = []
        let canvases = [
            ("overview", overview()), ("application", application()), ("registration", registration()),
            ("enrollment", enrollment()), ("boxed", boxedForm())
        ]
        for (name, canvas) in canvases {
            let data = canvas.finish()
            documents.append(DummyDocument(name: "\(name)-text", data: data, items: canvas.items))
            documents.append(DummyDocument(name: "\(name)-scan", data: scanned(data), items: canvas.items))
            if name == "boxed" {
                documents.append(DummyDocument(name: "rotated-text", data: rotated(data, [90, 270]), items: canvas.items))
                documents.append(DummyDocument(name: "rotated-scan", data: rotated(scanned(data), [90, 180]), items: canvas.items))
            }
        }
        documents.append(formFields())
        return documents
    }()
}
