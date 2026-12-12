import Foundation

extension AppState {
    /// Adds Hana Bank currency conversion rows ("100 eur", "$250", "5만원 usd") when the opt-in setting is on.
    /// Never waits for the network: without cached rates it starts a background fetch and the rows appear
    /// when it finishes (the launcher re-runs the current query).
    func withCurrencyRows(_ rows: [LauncherRow], for trimmed: String) -> [LauncherRow] {
        guard settingsStore.settings.currencyConversionEnabled,
              let parsed = CurrencyQueryParser.parse(trimmed) else { return rows }
        let service = HanaRateService.shared
        service.refreshIfNeeded { [weak self] in
            guard let self else { return }
            let current = self.query.trimmingCharacters(in: .whitespacesAndNewlines)
            if CurrencyQueryParser.parse(current) != nil {
                self.onQueryChanged(self.query)
            }
        }
        guard let table = service.table else { return rows }
        let made = CurrencyRows.make(parsed, table: table, fetchedAt: service.fetchedAt)
        guard !made.isEmpty else { return rows }
        let currencyRows: [LauncherRow] = made.map {
            .instant(.calculator(expression: $0.expression, result: $0.result, score: 2000))
        }
        // Keep explicit AI results on top so Enter still opens the first AI match.
        let index = rows.firstIndex { row in
            if case .aiDocument = row { return false }
            return true
        } ?? rows.count
        var out = rows
        out.insert(contentsOf: currencyRows, at: index)
        return out
    }
}
