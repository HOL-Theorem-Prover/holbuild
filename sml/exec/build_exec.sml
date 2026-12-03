structure HolbuildBuildExec =
struct
  open HolbuildBuildExecBase
       HolbuildBuildExecCheckpointStorage
       HolbuildBuildExecTheoryCache
       HolbuildBuildExecProofSetup
       HolbuildBuildExecTheoryActions
       HolbuildBuildExecLocalBuild
       HolbuildBuildExecScheduling
       HolbuildBuildExecRemoteClient
       HolbuildBuildExecWorkerInputs
       HolbuildBuildExecWorkerCache
       HolbuildBuildExecWorkerDiagnostics
       HolbuildBuildExecSharedCheckpoints
       HolbuildBuildExecWorkerRun
       HolbuildBuildExecWorkerModules
       HolbuildBuildExecWorkerAction
end
