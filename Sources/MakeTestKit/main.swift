// SPDX-License-Identifier: GPL-3.0-or-later

// Writes the test kit (see TrigITTestKit): swift run MakeTestKit [folder]

import Foundation
import TrigITTestKit

let folder = URL(fileURLWithPath: CommandLine.arguments.dropFirst().first ?? "build/TrigIT test kit")
try TestKit.write(to: folder)
print("Wrote \(folder.path)")
