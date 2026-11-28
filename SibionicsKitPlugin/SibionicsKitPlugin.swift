import Foundation
import LoopKitUI
import SibionicsKit
import SibionicsKitUI

/// The Loop plugin entry point. It answers the host's one question — which CGM
/// manager type this bundle builds — and owns no manager logic.
public final class SibionicsKitPlugin: NSObject, CGMManagerUIPlugin {
    public var cgmManagerType: CGMManagerUI.Type? {
        SibionicsCGMManager.self
    }

    public override init() {
        super.init()
    }
}
