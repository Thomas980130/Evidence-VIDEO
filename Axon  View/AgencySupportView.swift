import SwiftUI

struct AgencySelectionView: View {
    @Binding var selection: String
    @Environment(\.dismiss) private var dismiss
    @State private var searchText = ""
    @State private var customAgency = ""

    var body: some View {
        List {
            Section("目前顯示") {
                Label(selection, systemImage: "building.2.fill")
                    .foregroundStyle(Theme.blue)
            }

            Section("自訂單位") {
                TextField("輸入警局、分局或執法單位名稱", text: $customAgency)
                Button("使用自訂名稱") {
                    let value = customAgency.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !value.isEmpty else { return }
                    selection = value
                    dismiss()
                }
                .disabled(customAgency.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }

            Section("美國聯邦與州級執法單位") {
                ForEach(filteredAgencies, id: \.self) { agency in
                    Button {
                        selection = agency
                        dismiss()
                    } label: {
                        HStack {
                            Text(agency).foregroundStyle(Theme.text)
                            Spacer()
                            if selection == agency {
                                Image(systemName: "checkmark").foregroundStyle(Theme.blue)
                            }
                        }
                    }
                }
            }
        }
        .scrollContentBackground(.hidden)
        .background(Theme.background)
        .navigationTitle("選擇單位")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $searchText, prompt: "搜尋單位")
    }

    private var filteredAgencies: [String] {
        guard !searchText.isEmpty else { return USLawEnforcementAgencies.all }
        return USLawEnforcementAgencies.all.filter {
            $0.localizedCaseInsensitiveContains(searchText)
        }
    }
}

struct ContactSupportView: View {
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                Text("選擇聯絡方式")
                    .font(.title2.weight(.bold))
                Text("管理員提供 QQ 與微信導向連結後，這裡會直接開啟對應的客服頁面。")
                    .foregroundStyle(Theme.muted)
                    .fixedSize(horizontal: false, vertical: true)
                supportRow(icon: "bubble.left.and.bubble.right.fill", title: "QQ", subtitle: "導向連結待設定")
                supportRow(icon: "message.fill", title: "微信", subtitle: "導向連結待設定")
            }
            .padding(20)
        }
        .background(Theme.background.ignoresSafeArea())
        .navigationTitle("聯絡我們")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func supportRow(icon: String, title: String, subtitle: String) -> some View {
        HStack(spacing: 14) {
            Image(systemName: icon)
                .font(.title3)
                .foregroundStyle(Theme.muted)
                .frame(width: 42, height: 42)
                .background(.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.headline)
                Text(subtitle).font(.caption).foregroundStyle(Theme.muted)
            }
            Spacer()
            Text("待設定").font(.caption.weight(.semibold)).foregroundStyle(Theme.muted)
        }
        .padding(16)
        .background(Theme.card, in: RoundedRectangle(cornerRadius: 8))
        .accessibilityElement(children: .combine)
    }
}

private enum USLawEnforcementAgencies {
    static let all = federal + state

    static let federal = [
        "Bureau of Alcohol, Tobacco, Firearms and Explosives",
        "Drug Enforcement Administration",
        "Federal Bureau of Investigation",
        "Federal Protective Service",
        "U.S. Capitol Police",
        "U.S. Customs and Border Protection",
        "U.S. Immigration and Customs Enforcement",
        "U.S. Marshals Service",
        "U.S. Park Police",
        "U.S. Secret Service"
    ]

    static let state = [
        "Alabama Law Enforcement Agency", "Alaska State Troopers",
        "Arizona Department of Public Safety", "Arkansas State Police",
        "California Highway Patrol", "Colorado State Patrol", "Connecticut State Police",
        "Delaware State Police", "District of Columbia Metropolitan Police Department",
        "Florida Highway Patrol", "Georgia State Patrol", "Hawaii Department of Law Enforcement",
        "Idaho State Police", "Illinois State Police", "Indiana State Police", "Iowa State Patrol",
        "Kansas Highway Patrol", "Kentucky State Police", "Louisiana State Police", "Maine State Police",
        "Maryland State Police", "Massachusetts State Police", "Michigan State Police",
        "Minnesota State Patrol", "Mississippi Highway Patrol", "Missouri State Highway Patrol",
        "Montana Highway Patrol", "Nebraska State Patrol", "Nevada State Police",
        "New Hampshire State Police", "New Jersey State Police", "New Mexico State Police",
        "New York State Police", "North Carolina State Highway Patrol", "North Dakota Highway Patrol",
        "Ohio State Highway Patrol", "Oklahoma Highway Patrol", "Oregon State Police",
        "Pennsylvania State Police", "Rhode Island State Police", "South Carolina Highway Patrol",
        "South Dakota Highway Patrol", "Tennessee Highway Patrol", "Texas Department of Public Safety",
        "Utah Highway Patrol", "Vermont State Police", "Virginia State Police", "Washington State Patrol",
        "West Virginia State Police", "Wisconsin State Patrol", "Wyoming Highway Patrol"
    ]
}
