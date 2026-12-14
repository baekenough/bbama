import SwiftUI

/// Settings → 일반: tracking-number rows in the launcher.
struct ParcelTrackingSettingsSection: View {
    @ObservedObject var settingsStore: SettingsStore

    var body: some View {
        Section("택배 배송조회") {
            Toggle("송장번호만 입력해도 배송조회 줄 보여주기 (10~14자리 숫자)",
                   isOn: $settingsStore.settings.parcelTracking.detectBareNumbers)
            Picker("먼저 보여줄 택배사", selection: $settingsStore.settings.parcelTracking.preferredCarrierID) {
                Text("기본 순서").tag("")
                ForEach(ParcelCarrier.domestic) { carrier in
                    Text(carrier.name).tag(carrier.id)
                }
            }
            Text("‘택배 6894-1234-5678’처럼 입력하면 모든 택배사 조회 줄이 맨 위에, 번호만 입력하면 다른 결과 아래에 나옵니다. Enter를 누르면 택배사 공식 조회 페이지가 브라우저에서 열립니다. 번호가 겹치는 택배사가 많아(예: 12자리는 CJ·롯데·한진·GS) 자릿수가 맞는 곳을 모두 보여줍니다. 전화번호(0으로 시작), 사업자·주민번호 형식은 제외합니다.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
