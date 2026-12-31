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
        VStack(alignment: .leading, spacing: MeetSpace.s300) {
            MeetSettingsPageHeader(title: "Profile")
            MeetSettingsCard {
                photoRow
                MeetCardDivider()
                nameRow
                MeetCardDivider()
                emailsRow
            }
            if let error = profile.editError { MeetRowDescription(text: error) }
        }.padding(.top, MeetSettingsMetrics.top - MeetLayout.pageTop)
    }

    private var photoRow: some View {
        HStack(spacing: MeetSpace.s200) {
            MeetOwnerAvatar(profile: profile, size: MeetProfileMetrics.avatar).meetShellMeasurement("profile-avatar")
            MeetCardHeading(title: "Photo", detail: "Shown next to your promises, comments and meetings")
                .frame(maxWidth: .infinity, alignment: .leading)
            MeetButton(title: "Change photo", variant: .secondary, active: photoMenu) { photoMenu.toggle() }
                .meetGlassMenu(isPresented: $photoMenu, width: MeetPeopleMetrics.photoMenuWidth, items: photoItems, label: "Photo")
                .meetShellMeasurement("profile-change-photo")
        }.padding(.horizontal, MeetSpace.s250).padding(.vertical, MeetSpace.s200)
    }
    private var photoItems: [MeetGlassMenuItem] {
        var items = [MeetGlassMenuItem(id: "photo-change", title: "Choose photo…", icon: .objectImage) { choosePhoto() }]
        if profile.hasPhoto {
            items.append(MeetGlassMenuItem(id: "photo-remove", title: "Remove photo", icon: .trash2) { profile.setPhoto(nil) })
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
        HStack(spacing: MeetSpace.s200) {
            MeetCardHeading(title: "Name", detail: "How Since and your agent call you")
                .frame(maxWidth: .infinity, alignment: .leading)
            Group {
                if editing {
                    MeetInlineEditField(text: $draft, style: .body, placeholder: "Your name", limit: OwnerNameDefault.nameLimit,
                                        accessibilityName: "Name", commit: commit, cancel: { editing = false })
                        .frame(width: MeetProfileMetrics.nameField)
                } else {
                    Text(profile.profile.name.isEmpty ? "Add your name" : profile.profile.name).meetText(.body)
                        .foregroundStyle((profile.profile.name.isEmpty ? MeetColor.textTertiary : .textPrimary).color)
                        .lineLimit(1).truncationMode(.tail)
                        .meetEditTrigger("Rename", action: begin)
                        .accessibilityLabel("Name").accessibilityValue(profile.profile.name)
                }
            }.meetShellMeasurement("profile-name")
        }.padding(.horizontal, MeetSpace.s250).padding(.vertical, MeetSpace.s200)
    }
    private func begin() { draft = profile.profile.name; editing = true }
    private func commit() {
        profile.setName(draft)
        editing = false
    }

    private var emailsRow: some View {
        HStack(alignment: .top, spacing: MeetSpace.s200) {
            MeetCardHeading(title: "Emails", detail: "From your calendar accounts. Since uses them to recognise you")
                .frame(maxWidth: .infinity, alignment: .leading)
            VStack(alignment: .trailing, spacing: MeetSpace.s050) {
                if profile.profile.emails.isEmpty {
                    Text("None yet").meetText(.footnote).foregroundStyle(MeetColor.textTertiary.color)
                } else {
                    ForEach(profile.profile.emails, id: \.self) { email in
                        Text(email).meetText(.footnote).foregroundStyle(MeetColor.textSecondary.color).lineLimit(1).textSelection(.enabled)
                    }
                }
            }.meetShellMeasurement("profile-emails")
        }.padding(.horizontal, MeetSpace.s250).padding(.vertical, MeetSpace.s200)
    }
}

enum MeetProfileMetrics {
    static let avatar: CGFloat = 48
    static let initial: CGFloat = 20
    static let nameField: CGFloat = 260
}

/// The owner's avatar: the profile photo, else the initial on avatar/self.
struct MeetOwnerAvatar: View {
    let profile: OwnerProfileModel
    var size: CGFloat = MeetProfileMetrics.avatar
    var body: some View {
        Group {
            if let image = profile.image {
                Image(nsImage: image).resizable().scaledToFill()
            } else {
                Text(MeetInitials.fit(profile.initials, size: size))
                    .meetDocumentText(MeetDocumentType(size: MeetProfileMetrics.initial, lineHeight: ceil(MeetProfileMetrics.initial * 1.3),
                                                       weight: MeetWeight.semibold, tracking: 0))
                    .foregroundStyle(MeetColor.avatarSelfFg.color).lineLimit(1).fixedSize()
                    .frame(width: size, height: size).background(MeetColor.avatarSelfBg.color)
            }
        }.frame(width: size, height: size).clipShape(Circle()).accessibilityHidden(true)
    }
}
