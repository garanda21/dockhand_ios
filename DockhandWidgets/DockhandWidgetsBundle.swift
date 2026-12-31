import SwiftUI
import WidgetKit

@main
struct DockhandWidgetsBundle: WidgetBundle {
    var body: some Widget {
        EnvironmentStatusWidget()
        EnvironmentsOverviewWidget()
    }
}
