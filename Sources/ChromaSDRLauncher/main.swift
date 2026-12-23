import ChromaSDRBuiltins
import ChromaSDRApp
import ChromaSDRScripting
import SwiftUI

PythonScriptEngine.runWorkerIfRequested()
FeaturePacks.shared.load(bundledPack)
ChromaSDRApp.main()
