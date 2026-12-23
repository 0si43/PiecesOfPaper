import PencilKit

/// Keeps the on-screen keyboard away while strokes are selected.
///
/// On iPadOS 27 the view PencilKit makes first responder after a lasso accepts text input,
/// so UIKit brings up the keyboard. That view supplies no input view of its own and UIKit
/// then looks up the responder chain, which reaches this canvas (issue #346).
final class KeyboardlessCanvasView: PKCanvasView {
    // An empty inputView would leave the shortcuts bar on top of the tool picker;
    // an input view controller replaces that too
    private lazy var emptyInputViewController: UIInputViewController = {
        let controller = UIInputViewController()
        controller.view = UIInputView(frame: .zero, inputViewStyle: .default)
        return controller
    }()

    override var inputViewController: UIInputViewController? { emptyInputViewController }
}
