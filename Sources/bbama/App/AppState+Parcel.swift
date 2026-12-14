import Foundation

extension AppState {
    /// Adds carrier tracking rows for a waybill number: on top for `택배 <번호>`, below everything for a bare number.
    func withParcelRows(_ rows: [LauncherRow], for trimmed: String) -> [LauncherRow] {
        let settings = settingsStore.settings.parcelTracking
        guard let parsed = ParcelTracking.parse(trimmed, detectBare: settings.detectBareNumbers) else { return rows }
        let parcelRows: [LauncherRow] = ParcelTracking.matches(for: parsed, preferredID: settings.preferredCarrierID)
            .map { .webSearch($0) }
        guard !parcelRows.isEmpty else { return rows }
        if parsed.explicit {
            // Keep explicit AI results on top so Enter still opens the first AI match.
            let index = rows.firstIndex { row in
                if case .aiDocument = row { return false }
                return true
            } ?? rows.count
            var out = rows
            out.insert(contentsOf: parcelRows, at: index)
            return out
        }
        return rows + parcelRows
    }
}
