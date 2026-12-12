import SwiftUI

/// Settings → 일반: opt-in launcher currency conversion (needs the network).
struct CurrencySettingsSection: View {
    @ObservedObject var settingsStore: SettingsStore

    var body: some View {
        Section("환율 계산") {
            Toggle("런처에서 환율 계산 (예: 100 eur, $250, 1000엔, 5만원 usd)",
                   isOn: $settingsStore.settings.currencyConversionEnabled)
            Text("하나은행이 고시한 ‘송금 보낼 때’ 환율로 원화를 계산하고, 매매기준율 결과도 함께 보여줍니다. 켜두면 환율 질의를 입력할 때만 하나은행 환율조회 페이지에 접속하며, 오늘 날짜 외에 검색어나 문서 내용은 보내지 않습니다. 받은 환율은 10분 동안 재사용합니다. Enter를 누르면 금액이 복사됩니다.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
