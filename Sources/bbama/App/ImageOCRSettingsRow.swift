import SwiftUI

/// Settings → 인덱싱 → 대상 문서 확장자: opt-in on-device text recognition for images and scanned PDFs.
struct ImageOCRSettingsRow: View {
    @ObservedObject var settingsStore: SettingsStore

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Toggle("이미지·스캔 PDF 속 글자도 검색 (이 Mac에서 문자 인식)", isOn: Binding(
                get: { ImageOCR.isEnabled(allowedExtensions: settingsStore.settings.allowedExtensions) },
                set: { on in ImageOCR.setEnabled(on, allowedExtensions: &settingsStore.settings.allowedExtensions) }
            ))
            Text("사진·스크린샷(\(ImageOCR.imageExtensions.joined(separator: ", ")))과 글자가 거의 없는 PDF(앞 \(ImageOCR.maxPDFPages)쪽까지)의 글자를 macOS 내장 문자 인식(Vision)으로 이 Mac 안에서 읽습니다. 이미지와 문자 인식 결과가 있는 PDF는 AI 검색과 기억 카드 생성에서 제외합니다. 처음 켜면 이미지 수에 따라 CPU를 꽤 쓰므로 기본값은 꺼짐입니다. 가로세로 \(ImageOCR.minLongestSide)px 미만 아이콘과 온라인 전용 클라우드 파일은 읽지 않으며, '사진(Pictures)' 폴더처럼 제외된 폴더도 그대로 제외됩니다. 이미 색인된 스캔 PDF는 파일이 바뀌거나 색인을 초기화하면 다시 읽습니다.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}
