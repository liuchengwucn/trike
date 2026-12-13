import SwiftUI
import UIKit

/// Keeps the edge swipe back on a page whose navigation bar is hidden. Hiding the bar
/// leaves the navigation controller's pop gesture without a delegate that lets it begin, so the
/// swipe does nothing; this sets a delegate that allows it whenever there is a page to go back to.
/// On iPhone the split view is collapsed into one stack and the terminal page is pushed onto it,
/// so the swipe returns to the list; on iPad the detail column has nothing under it.
///
/// While the page shows, the full-width "content" back swipe (iOS 26) is turned off: a horizontal
/// swipe on the terminal switches panes or selects text. The edge swipe stays.
struct BackSwipe: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> Controller { Controller() }
    func updateUIViewController(_ controller: Controller, context: Context) {}

    final class Controller: UIViewController {
        private weak var attached: UINavigationController?
        /// The pop gesture's delegate before this page set its own (put back when the page goes).
        private weak var originalDelegate: (any UIGestureRecognizerDelegate)?
        private var replacedDelegate = false
        /// The content swipe's state before this page turned it off (restored when it goes).
        private var contentPopWasEnabled: Bool?

        override func viewDidLoad() {
            super.viewDidLoad()
            view.isUserInteractionEnabled = false
        }

        override func viewWillAppear(_ animated: Bool) {
            super.viewWillAppear(animated)
            attach()
        }

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            attach()
        }

        override func viewWillDisappear(_ animated: Bool) {
            super.viewWillDisappear(animated)
            restore()
        }

        private func attach() {
            guard let navigation = navigationController else { return }
            attached = navigation
            if let pop = navigation.interactivePopGestureRecognizer, pop.delegate !== PopGestureDelegate.shared {
                originalDelegate = pop.delegate
                replacedDelegate = true
                pop.delegate = PopGestureDelegate.shared
            }
            navigation.interactivePopGestureRecognizer?.isEnabled = true
            if #available(iOS 26, *), let contentPop = navigation.interactiveContentPopGestureRecognizer {
                if contentPopWasEnabled == nil { contentPopWasEnabled = contentPop.isEnabled }
                contentPop.isEnabled = false
            }
        }

        /// Puts back what `attach()` changed. A swipe back under way keeps going: the delegate is only
        /// asked when a swipe begins.
        private func restore() {
            guard let navigation = attached else { return }
            if replacedDelegate, navigation.interactivePopGestureRecognizer?.delegate === PopGestureDelegate.shared {
                navigation.interactivePopGestureRecognizer?.delegate = originalDelegate
            }
            replacedDelegate = false
            originalDelegate = nil
            guard let enabled = contentPopWasEnabled else { return }
            contentPopWasEnabled = nil
            if #available(iOS 26, *) {
                navigation.interactiveContentPopGestureRecognizer?.isEnabled = enabled
            }
        }
    }
}

/// Lets a navigation controller's pop gesture begin when there is a page under the top one.
private final class PopGestureDelegate: NSObject, UIGestureRecognizerDelegate {
    static let shared = PopGestureDelegate()

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        var responder: UIResponder? = gestureRecognizer.view
        while let current = responder {
            if let navigation = current as? UINavigationController {
                return navigation.viewControllers.count > 1 && navigation.transitionCoordinator == nil
            }
            responder = current.next
        }
        return false
    }
}
