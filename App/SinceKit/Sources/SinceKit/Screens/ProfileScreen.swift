import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Settings › Profile: photo, name and the
/// owner's calendar addresses. Everything shown comes from the owner's database.
struct ProfileScreen: View {
    @Bindable var profile: OwnerProfileModel
    @State private var editing = false
    @State private var draft = ""
    @State private var photoMenu = false
    var body: some View {
        VStack(alignment: .leading, spacing: DSSpace.s300) {
            DSSettingsPageHeader(title: "Profile")
            DSSettingsCard {
                photoRow
                DSCardDivider()
                nameRow
                DSCardDivider()
                emailsRow
            }
            if let error = profile.editError { DSRowDescription(text: error) }
        }.padding(.top, DSSettingsMetrics.top - DSLayout.pageTop)
    }

    private var photoRow: some View {
        HStack(spacing: DSSpace.s200) {
            OwnerAvatar(profile: profile, size: ProfileMetrics.avatar).dsShellMeasurement("profile-avatar")
            DSCardHeading(title: "Photo", detail: "Shown next to your promises, comments and meetings")
                .frame(maxWidth: .infinity, alignment: .leading)
            DSButton(title: "Change photo", variant: .secondary, active: photoMenu) { photoMenu.toggle() }
                .dsGlassMenu(isPresented: $photoMenu, width: DSPeopleMetrics.photoMenuWidth, items: photoItems, label: "Photo")
                .dsShellMeasurement("profile-change-photo")
        }.padding(.horizontal, DSSpace.s250).padding(.vertical, DSSpace.s200)
    }
    private var photoItems: [DSGlassMenuItem] {
        var items = [DSGlassMenuItem(id: "photo-change", title: "Choose photo…", icon: .objectImage) { choosePhoto() }]
        if profile.hasPhoto {
            items.append(DSGlassMenuItem(id: "photo-remove", title: "Remove photo", icon: .trash2) { profile.setPhoto(nil) })
        }
        return items
    }
    private func choosePhoto() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task {
            // Reading a camera photo off the main thread; the model shrinks it there too.
            let data = await Task.detached(priority: .userInitiated) { try? Data(contentsOf: url) }.value
            if let data { profile.setPhoto(data) }
        }
    }

    private var nameRow: some View {
        HStack(spacing: DSSpace.s200) {
            DSCardHeading(title: "Name", detail: "How Since and your agent call you")
                .frame(maxWidth: .infinity, alignment: .leading)
            Group {
                if editing {
                    DSInlineEditField(text: $draft, style: .body, placeholder: "Your name", limit: OwnerNameDefault.nameLimit,
                                        accessibilityName: "Name", commit: commit, cancel: { editing = false })
                        .frame(width: ProfileMetrics.nameField)
                } else {
                    Text(profile.profile.name.isEmpty ? "Add your name" : profile.profile.name).dsText(.body)
                        .foregroundStyle((profile.profile.name.isEmpty ? DSColor.textTertiary : .textPrimary).color)
                        .lineLimit(1).truncationMode(.tail)
                        .dsEditTrigger("Rename", action: begin)
                        .accessibilityLabel("Name").accessibilityValue(profile.profile.name)
                }
            }.dsShellMeasurement("profile-name")
        }.padding(.horizontal, DSSpace.s250).padding(.vertical, DSSpace.s200)
    }
    private func begin() { draft = profile.profile.name; editing = true }
    private func commit() {
        profile.setName(draft)
        editing = false
    }

    private var emailsRow: some View {
        HStack(alignment: .top, spacing: DSSpace.s200) {
            DSCardHeading(title: "Emails", detail: "From your calendar accounts. Since uses them to recognise you")
                .frame(maxWidth: .infinity, alignment: .leading)
            VStack(alignment: .trailing, spacing: DSSpace.s050) {
                if profile.profile.emails.isEmpty {
                    Text("None yet").dsText(.footnote).foregroundStyle(DSColor.textTertiary.color)
                } else {
                    ForEach(profile.profile.emails, id: \.self) { email in
                        Text(email).dsText(.footnote).foregroundStyle(DSColor.textSecondary.color).lineLimit(1).textSelection(.enabled)
                    }
                }
            }.dsShellMeasurement("profile-emails")
        }.padding(.horizontal, DSSpace.s250).padding(.vertical, DSSpace.s200)
    }
}

enum ProfileMetrics {
    static let avatar: CGFloat = 48
    static let initial: CGFloat = 20
    static let nameField: CGFloat = 260
}

/// The owner's avatar: the profile photo, else the initial on avatar/self.
struct OwnerAvatar: View {
    let profile: OwnerProfileModel
    var size: CGFloat = ProfileMetrics.avatar
    var body: some View {
        Group {
            if let image = profile.image {
                Image(nsImage: image).resizable().scaledToFill()
            } else {
                Text(NameInitials.fit(profile.initials, size: size))
                    .dsDocumentText(DSDocumentType(size: ProfileMetrics.initial, lineHeight: ceil(ProfileMetrics.initial * 1.3),
                                                       weight: DSWeight.semibold, tracking: 0))
                    .foregroundStyle(DSColor.avatarSelfFg.color).lineLimit(1).fixedSize()
                    .frame(width: size, height: size).background(DSColor.avatarSelfBg.color)
            }
        }.frame(width: size, height: size).clipShape(Circle()).accessibilityHidden(true)
    }
}
