#if DEBUG
    import ForemanLaunch
    import ForemanStore
    import Foundation

    /// Opens a sheet at launch for screenshots (`-ForemanShowSheet`). See `AppConfiguration`.
    @MainActor
    enum DebugSheets {
        static func sheet(named name: String, model: AppModel) -> ActiveSheet? {
            switch name {
            case "new":
                return .newFeature(projectId: model.defaultProjectIdForNewFeature)
            case "settings":
                return model.projects.first?.id.map { .projectSettings($0) }
            case "sendBack":
                return model.featureSelection.first.map { .sendBack($0) }
            case "merge":
                return model.featureSelection.first.map { .merge($0) }
            case "bulk":
                return .bulkExecute(previewPlan(model.selectedFeatures))
            default:
                return nil
            }
        }

        /// A plausible plan without `BatchPlanner` (stubbed until ForemanLaunch lands): closed features are
        /// skipped, the first two others start and the rest queue.
        static func previewPlan(_ features: [Feature]) -> BatchPlan {
            var plan = BatchPlan()
            for feature in features {
                if feature.status.isClosed {
                    plan.skipped.append(.init(feature: feature, reason: .closed(feature.status)))
                } else if plan.toStart.count < 2 {
                    plan.toStart.append(feature)
                } else {
                    plan.toQueue.append(feature)
                }
            }
            if !plan.toQueue.isEmpty {
                plan.warnings.append("homelab-site doesn't use worktrees: its sessions would share one checkout.")
            }
            return plan
        }
    }
#endif
