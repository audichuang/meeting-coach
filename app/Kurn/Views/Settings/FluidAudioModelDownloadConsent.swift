import SwiftUI

struct FluidAudioModelDownloadConsent: ViewModifier {
    @Bindable var downloads: ModelDownloadController
    let owner: UUID
    let settings: AppSettings

    func body(content: Content) -> some View {
        content.kurnDialog(
            isPresented: downloads.alertBinding(\.showingFluidAudioModelConsent, owner: owner, hidden: false),
            iconSystemName: "arrow.down.circle.fill",
            iconTint: Theme.info,
            title: NSLocalizedString("settings.model_download.title", comment: ""),
            message: FluidAudioModelPresentation.consentMessage(
                modelName: downloads.pendingFluidAudioModelName,
                approximateBytes: downloads.pendingFluidAudioModelBytes
            ),
            primaryTitle: NSLocalizedString("settings.model_download.allow", comment: ""),
            primaryAction: { downloads.confirmFluidAudioModel(settings: settings) },
            secondaryTitle: NSLocalizedString("common.cancel", comment: ""),
            secondaryAction: { downloads.cancelFluidAudioModel() }
        )
    }
}

extension View {
    func fluidAudioModelDownloadConsent(_ downloads: ModelDownloadController, owner: UUID, settings: AppSettings) -> some View {
        modifier(FluidAudioModelDownloadConsent(downloads: downloads, owner: owner, settings: settings))
    }
}
