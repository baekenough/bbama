import Foundation

extension BinaryInteger {
    /// Count with thousands separators (11733 -> "11,733"). Always a comma, independent of the user's locale,
    /// to match the "개/회/노드" labels it sits next to.
    var groupedString: String {
        let digits = String(self.magnitude)
        var out = ""
        for (i, ch) in digits.enumerated() {
            if i > 0 && (digits.count - i) % 3 == 0 { out.append(",") }
            out.append(ch)
        }
        return self < 0 ? "-" + out : out
    }
}
