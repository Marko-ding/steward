# SPDX-License-Identifier: Apache-2.0

# Without optional callbacks, like most implementations.
Mox.defmock(Steward.MockController, for: Steward.Controller, skip_optional_callbacks: true)
Mox.defmock(Steward.MockWorker, for: [Steward.Worker, Oban.Worker], skip_optional_callbacks: true)

# Implements `c:Steward.Controller.load_for_processing/1`.
Mox.defmock(Steward.MockProcessingController, for: Steward.Controller)
