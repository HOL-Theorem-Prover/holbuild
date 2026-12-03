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
       HolbuildBuildExecWorkerSupport
       HolbuildBuildExecSharedCheckpoints
       HolbuildBuildExecWorkerRun
       HolbuildBuildExecWorkerModules
       HolbuildBuildExecWorkerAction
end
