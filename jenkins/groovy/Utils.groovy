// splits incoming clouds into a list
// alternately loads defaults for environment into a list
def SplitClouds(shard_environment,cloud_names) {
    def clouds
    if (cloud_names) {
        clouds = cloud_names.split(' ')
    } else {
        clouds = sh(
            returnStdout: true,
            script: 'scripts/release_clouds.sh '+shard_environment
        ).trim().split(' ');
    }
    return clouds
}

def SplitNomadRegions(environment,region_names) {
    if (!region_names) {
        region_names = sh(
            returnStdout: true,
            script: """#!/bin/bash
. ./sites/${environment}/stack-env.sh
echo \$NOMAD_REGIONS"""
        ).trim()
    }
    if (!region_names) {
        error("no nomad region_names entered or in stack-env.sh")
    }

    return region_names.split(' ')
}

// Runs the deploy branches of a release-nomad pipeline. addBranches(target, branches)
// puts the branches for one region (or cloud) into the map. With the PARALLEL job
// parameter set to false the targets run one at a time in list order, and the first
// failure stops the release before the next target starts. Otherwise, and when the
// job has no PARALLEL parameter, every branch of every target runs at once.
def RunRegionBranches(targets, addBranches) {
    def runParallel = (env.PARALLEL == null || env.PARALLEL.toString().toLowerCase() != 'false')
    if (runParallel) {
        echo "PARALLEL=true: deploying to ${targets.size()} regions at once: ${targets}"
        def branches = [:]
        for (def i = 0; i < targets.size(); i++) {
            addBranches(targets[i], branches)
        }
        parallel branches
        return
    }

    echo "PARALLEL=false: deploying to ${targets.size()} regions one at a time, in this order: ${targets}"
    for (def i = 0; i < targets.size(); i++) {
        def target = targets[i]
        echo "=== ${target} (${i + 1} of ${targets.size()}) ==="
        def branches = [:]
        addBranches(target, branches)
        try {
            parallel branches
        } catch (err) {
            def remaining = targets.size() - i - 1
            echo "=== ${target}: FAILED. Stopping the release; ${remaining} region(s) not started ==="
            throw err
        }
        echo "=== ${target}: done ==="
    }
}

def ReplicateImageOracle(image_type) {
    sh(
        script: """#!/bin/bash
        export FORCE_BUILD_IMAGE=true
        export IMAGE_TYPE="${image_type}"
        # copy new image to root tenancy
        export DEST_COMPARTMENT_USE_TENANCY="true"
        scripts/replicate-image-oracle.sh
        exit \$?"""
    )
}
def SetupOCI() {
    withCredentials([
        file(credentialsId: 'oci-jenkins-config', variable: 'OCI_CLI_CONFIG_FILE'),
        file(credentialsId: 'oci-jenkins-pem', variable: 'OCI_CLI_KEY_FILE')
    ]) {
        sh 'rm -rf ~/.oci'
        sh 'mkdir -p ~/.oci'
        sh 'cp "$OCI_CLI_CONFIG_FILE" ~/.oci/config'
        sh 'cp "$OCI_CLI_KEY_FILE" ~/.oci/private-key.pem'
    }
}
def SetupAnsible() {
    withCredentials([
        string(credentialsId: 'ansible-vault-password', variable: 'ANSIBLE_VAULT_PASSWORD_PATH'),
    ]) {
        sh 'echo "$ANSIBLE_VAULT_PASSWORD_PATH" > ./.vault-password.txt'
    }
}
def CheckSkipBuild(image_type, environment, force_build) {
    echo "checking for existing ${image_type} images before building, FORCE_BUILD_IMAGE is ${force_build}"
    def checkOutput = sh(
        returnStatus: true,
        script: """#!/bin/bash
        export IMAGE_TYPE="${image_type}"
        export CLOUDS=\$(scripts/release_clouds.sh ${environment})
        SKIP_BUILD=false
        if [[ "${force_build}" != "true" ]]; then
            scripts/check-build-oracle-image-for-clouds.sh && SKIP_BUILD=true
        fi
        if \$SKIP_BUILD; then
            exit 1
        fi"""
    )
    // echo checkOutput;
    return (checkOutput == 1);
}

// Checks out one ref from one remote. Returns true on success, and false only
// when that remote simply does not have the ref. Anything else (auth, network,
// a broken workspace) is rethrown so the retry() around the caller can handle
// it, since those are worth retrying and a missing ref is not.
def TryCheckoutRef(url, ref, credentials, useSubmodules) {
  try {
    if (useSubmodules) {
      checkout([$class: 'GitSCM', branches: [[name: "origin/${ref}"]], extensions: [[$class: 'SubmoduleOption', disableSubmodules: false, parentCredentials: false, recursiveSubmodules: true, reference: '', trackingSubmodules: false]], userRemoteConfigs: [[credentialsId: credentials, url: url]]])
    } else {
      git branch: ref, url: url, credentialsId: credentials
    }
    return true
  } catch (hudson.AbortException e) {
    if (e.toString().contains('Couldn\'t find any revision to build')) {
      return false
    }
    throw e
  }
}

// True when the mirror served a branch that github has already moved past.
//
// A missing ref sends us to github, but a *stale* one does not: the ref exists
// on both sides, the mirror's copy is just older than github's by up to one
// pull interval. Every job defaults to main and people run jobs right after
// merging, so that window is exactly when it bites. One ls-remote over the ssh
// key the build already holds closes it.
//
// Anything inconclusive means false, keep the mirror copy: no local sha, a ref
// that is not a branch (a tag matches nothing under refs/heads and is immutable
// anyway), or an ls-remote that failed -- an unreachable github is the outage
// the mirror exists for.
def MirrorRefIsStale(repoName, ref, originUrl) {
  def shas
  try {
    shas = sh(
      returnStdout: true,
      script: """#!/bin/bash
# bounded and non-interactive: when github is the thing that is down, this runs
# on the happy path of every build, so it must lose fast rather than hang on a
# connect timeout or a credential prompt.
export GIT_TERMINAL_PROMPT=0
TIMEOUT=""
command -v timeout >/dev/null 2>&1 && TIMEOUT="timeout 20"
local_sha=\$(git rev-parse HEAD 2>/dev/null)
remote_sha=\$(\$TIMEOUT git ls-remote ${originUrl} refs/heads/${ref} 2>/dev/null | cut -f1)
echo "\$local_sha \$remote_sha"
exit 0"""
    ).trim().split(' ')
  } catch (InterruptedException e) {
    throw e
  } catch (Exception e) {
    echo "WARNING: couldn't compare the ${repoName} mirror against github (${e.getMessage()}), keeping the mirror copy"
    return false
  }
  if (shas.length < 2 || !shas[0] || !shas[1] || shas[0] == shas[1]) {
    return false
  }
  echo "WARNING: the ${repoName} mirror is behind github at ${ref} (${shas[0]} vs ${shas[1]}), checking out from github instead"
  return true
}

// Which credential to hand the mirror.
//
// Gitea serves infra-configuration and infra-provisioning anonymously and only
// infra-customizations-private needs a login (var.private_repos in
// nomad/gitea-mirror.hcl), so an https mirror needs no credential at all until
// the private repo is in scope. Defaulting to 'video-infra' there is worse than
// useless: it is an ssh deploy key, and the git plugin cannot turn one into
// basic auth for an https remote, so it would fail the one repo that would
// otherwise have worked anonymously.
//
// null means anonymous. INFRA_MIRROR_CREDENTIALS_ID names a username/password
// credential once the private repo is mirrored through here. A non-https
// mirrorUrl keeps the ssh key, which is the only thing that makes sense for it.
def MirrorCredentialsId(mirrorUrl) {
  // The https check comes first on purpose. INFRA_MIRROR_CREDENTIALS_ID names a
  // username/password credential, which is meaningless for an ssh remote, so
  // letting it win unconditionally would hand the git plugin the wrong kind of
  // credential the moment anyone configures a git@ mirror URL.
  if (!mirrorUrl || !mirrorUrl.startsWith('https://')) {
    return 'video-infra'
  }
  return env.INFRA_MIRROR_CREDENTIALS_ID ?: null
}

// Points origin back at the canonical remote after a mirror checkout.
//
// The mirror is a fetch accelerator and has to be invisible to everything
// downstream. Leaving remote.origin.url on it makes every later `git push
// origin` target a read-only mirror: that is exactly how the tag stage of all
// eight TagRelease jobs broke, since ApplyReleaseTagRelease pushes the release
// tag to origin in infra-configuration and infra-customization.
//
// Fetching is done by the time this runs, so nothing needs the mirror url any
// more; anything that wants it again passes it explicitly. Returns false if the
// remote could not be repointed, which the caller treats as a mirror failure --
// better to re-check out from github than to hand back a working tree whose
// origin lies.
def PointOriginAtCanonical(repoName, originUrl) {
  if (!originUrl) {
    return true
  }
  def rc = sh(
    returnStatus: true,
    script: """#!/bin/bash
git remote set-url origin '${originUrl}'"""
  )
  if (rc != 0) {
    echo "WARNING: checked out ${repoName} from the mirror but could not point origin back at ${originUrl}, using github instead"
    return false
  }
  return true
}

// Checks out one infra repo, preferring the in-region mirror when one is
// configured for it.
//
// The order matters. A mirror pulls from github on an interval, so it can be
// missing a tag pushed moments earlier. Falling straight back to main there
// would not fail the build, it would quietly build the wrong code -- which for
// a job provisioning a release is worse than failing. So a ref the mirror does
// not have is retried against github at the same ref, and only a ref github
// does not have either falls back to main, which is the long-standing
// behaviour for genuinely branch-less builds.
//
// Nothing about the mirror may fail a build: it is an availability measure, so
// a stopped job, a stale credential or an unresolvable hostname has to degrade
// to github rather than take the fleet's tooling down with it. Hence every
// mirror failure is caught here, where the caller's retry() would otherwise
// hit the mirror again on each attempt and fail all three.
//
// Mirror URLs are HTTPS, so they cannot reuse the github deploy key; see
// MirrorCredentialsId for which credential (if any) the mirror gets.
def CheckoutInfraRepo(repoName, branch, mirrorUrl, originUrl, useSubmodules) {
  if (mirrorUrl) {
    def mirrorCredentials = MirrorCredentialsId(mirrorUrl)
    echo "checking out ${repoName} at ${branch} from the in-region mirror"
    def mirrored = false
    try {
      mirrored = TryCheckoutRef(mirrorUrl, branch, mirrorCredentials, useSubmodules)
      if (!mirrored) {
        echo "WARNING: ${branch} is not in the ${repoName} mirror yet, trying github"
      }
    } catch (InterruptedException e) {
      throw e
    } catch (Exception e) {
      echo "WARNING: mirror checkout of ${repoName} failed (${e.getMessage()}), trying github"
    }
    if (mirrored && !MirrorRefIsStale(repoName, branch, originUrl)
        && PointOriginAtCanonical(repoName, originUrl)) {
      return
    }
  }
  if (TryCheckoutRef(originUrl, branch, 'video-infra', useSubmodules)) {
    return
  }
  echo "WARNING: couldn't find branch ${branch} in ${repoName} repo, falling back to main"
  if (!TryCheckoutRef(originUrl, 'main', 'video-infra', useSubmodules)) {
    error("could not check out ${repoName} at ${branch} or at main")
  }
}

// Checks out one ref of a public repo, preferring the in-region mirror.
//
// CheckoutInfraRepo is the wrong shape for a repo whose missing-ref behaviour
// belongs to the caller: jitsi-meet falls back to a release tag, not to main.
// This returns true when the ref was checked out and false when neither side
// had it, and leaves the decision about what to do next to the caller.
//
// refSpec reaches the git plugin verbatim, so "master", "release-9646" and
// "refs/tags/9646" all work. That is why this does not reuse TryCheckoutRef,
// which prefixes origin/ on its submodule path and would mangle a tag ref.
//
// As everywhere else, nothing about the mirror may fail a build: a missing ref,
// a stale credential or an unresolvable host degrades to origin.
def CheckoutPublicRef(repoName, refSpec, mirrorUrl, originUrl, originCredentials) {
  if (mirrorUrl) {
    echo "checking out ${repoName} at ${refSpec} from the in-region mirror"
    try {
      if (TryCheckoutSpec(mirrorUrl, refSpec, MirrorCredentialsId(mirrorUrl))) {
        // Only a branch can be stale; a tag is immutable, and MirrorRefIsStale
        // treats anything it cannot resolve as "keep the mirror copy".
        if (!MirrorRefIsStale(repoName, refSpec, originUrl)
            && PointOriginAtCanonical(repoName, originUrl)) {
          return true
        }
      } else {
        echo "WARNING: ${refSpec} is not in the ${repoName} mirror yet, trying github"
      }
    } catch (InterruptedException e) {
      throw e
    } catch (Exception e) {
      echo "WARNING: mirror checkout of ${repoName} failed (${e.getMessage()}), trying github"
    }
  }
  return TryCheckoutSpec(originUrl, refSpec, originCredentials)
}

// The fully qualified ref for refSpec, or null when it names no ref (a sha).
def QualifiedRef(refSpec) {
  if (refSpec ==~ /[0-9a-f]{7,40}/) {
    return null
  }
  return refSpec.startsWith('refs/') ? refSpec : "refs/heads/${refSpec}"
}

// Checks out refSpec alone: depth 1, no tags, and a refspec naming only that
// ref. A full fetch of jitsi-meet is ~450M and ~20s even from the in-region
// mirror, and the synthetics clone it every few minutes; this is ~135M and ~3s.
// Nothing downstream reads more history than the checked-out commit.
//
// Narrowing the refspec moves a missing ref from checkout time ("Couldn't find
// any revision to build") to fetch time, where the plugin reports it with the
// same AbortException as a network failure. So ask the remote first: exit 2
// from ls-remote --exit-code means it answered and has no such ref. Anything
// else -- a remote that needs a credential ls-remote does not have, a timeout --
// goes on to the checkout, which then either works or throws as it always has.
//
// A sha names no ref to narrow to, so it keeps the full fetch.
def TryCheckoutSpec(url, refSpec, credentials) {
  def ref = QualifiedRef(refSpec)
  if (ref) {
    def rc = sh(
      returnStatus: true,
      script: """#!/bin/bash
export GIT_TERMINAL_PROMPT=0
TIMEOUT=""
command -v timeout >/dev/null 2>&1 && TIMEOUT="timeout 20"
\$TIMEOUT git ls-remote --exit-code '${url}' '${ref}' >/dev/null 2>&1"""
    )
    if (rc == 2) {
      return false
    }
  }
  def remote = [url: url, credentialsId: credentials]
  def extensions = []
  if (ref) {
    def dest = ref.startsWith('refs/heads/') ? "refs/remotes/origin/${ref.substring(11)}" : ref
    remote.refspec = "+${ref}:${dest}"
    extensions = [[$class: 'CloneOption', shallow: true, depth: 1, noTags: true, honorRefspec: true, reference: '', timeout: 10]]
  }
  try {
    checkout scm: [$class: 'GitSCM',
                   userRemoteConfigs: [remote],
                   branches: [[name: refSpec]],
                   extensions: extensions], poll: false
    return true
  } catch (hudson.AbortException e) {
    if (e.toString().contains('Couldn\'t find any revision to build')) {
      return false
    }
    throw e
  }
}

def SetupRepos(branch) {
  sshagent (credentials: ['video-infra']) {
      def scmUrl = scm.getUserRemoteConfigs()[0].getUrl()
      // Only this clone can be mirrored. A build fetches infra-provisioning from
      // github three times: once for the Jenkinsfile, once for the workspace root
      // (both driven by the job's own pipeline SCM, which Jenkins runs before any
      // of this executes and which allows exactly one remote with no fallback),
      // and once here. Pointing the job SCM at the mirror would trade a github
      // outage for a mirror outage that stops every job even starting, so it
      // stays on github; this one gets the mirror with the usual fallback.
      //
      // useSubmodules false keeps the `git` step rather than GitSCM, which leaves
      // a named local branch behind. govern8 reads that back with rev-parse
      // --abbrev-ref, so switching to a detached HEAD here would quietly turn
      // every component's reported branch into "HEAD".
      dir('infra-provisioning') {
        retry(count: 3) {
          CheckoutInfraRepo('infra-provisioning', branch, env.INFRA_PROVISIONING_MIRROR_REPO, scmUrl, false)
        }
      }
      if (env.INFRA_CONFIGURATION_REPO) {
        dir('infra-configuration') {
            retry(count: 3) {
                CheckoutInfraRepo('infra-configuration', branch, env.INFRA_CONFIGURATION_MIRROR_REPO, env.INFRA_CONFIGURATION_REPO, true)
                SetupAnsible()
            }
        }
      }
      dir('infra-customization') {
        retry(count: 3) {
          CheckoutInfraRepo('infra-customization', branch, env.INFRA_CUSTOMIZATIONS_MIRROR_REPO, env.INFRA_CUSTOMIZATIONS_REPO, false)
        }
      }
      if (env.INFRA_CONFIGURATION_REPO) {
        sh 'cp -a infra-customization/* infra-configuration'
      }
      sh 'cp -a infra-customization/* infra-provisioning'
  }
}

def CreateImageOracle(image_type) {
    def image_script
    switch (env.IMAGE_TYPE) {
        case 'JVB':
            image_script = 'build-jvb-oracle.sh'
        break;
        case 'JicofoHotfix':
            image_script = 'build-jicofo-hotfix-oracle.sh'
        break;
        case 'Signal':
            image_script = 'build-signal-oracle.sh'
        break;
        case 'JavaJibri':
            image_script = 'build-java-jibri-oracle.sh'
        break;
        case 'Jigasi':
            image_script = 'build-jigasi-oracle.sh'
        break;
        case 'coTURN':
        case 'CoTURN':
            image_script = 'build-coturn-oracle.sh'
        break;
        case 'SeleniumGrid':
            image_script = 'build-selenium-grid-oracle.sh'
        break;
        case 'FocalBase':
            image_script = 'build-focal-base-oracle.sh'
        break;
        case 'JammyBase':
            image_script = 'build-jammy-base-oracle.sh'
        break;
        case 'NobleBase':
            image_script = 'build-noble-base-oracle.sh'
        break;
        default:
            def build_script_part_lower = env.IMAGE_TYPE.toLowerCase()
            def build_script_name = "build-${build_script_part_lower}-oracle.sh"
            if (fileExists("scripts/$build_script_name")) {
                image_script = build_script_name;
            } else {
                echo "No known image type ${env.IMAGE_TYPE}"
            }
        break;
    }

    if (image_script == false) {
        error("Build failed because no known image script")
    } else {
        echo "Running build script ${image_script} for type ${image_type}"
        sh(
            script: """#!/bin/bash
            export CLOUDS=\$(scripts/release_clouds.sh \$ENVIRONMENT)
            export FORCE_BUILD_IMAGE=true
            export ANSIBLE_FORCE_COLOR=True
            scripts/${image_script} ubuntu
            if [ \$? -eq 0 ]; then
                echo "Image creation successful"
            else
                echo "Failed to create image, skipping replication"
                exit 2
            fi"""
        )
    }
}

// use incoming branch/tag or tag repo with new tag based on build ID
def TagRelease(type,release,env_branch) {
    def tag_branch
    if (!env_branch) {
        sshagent (credentials: ['video-infra']) {        
            tag_branch = ApplyReleaseTagRelease(type,release)
            dir('infra-configuration') {
                ApplyReleaseTagRelease(type,release)
            }
            dir('infra-customization') {
                ApplyReleaseTagRelease(type,release)
            }
        }
        TriggerMirrorSync(tag_branch)
    } else {
        tag_branch = env_branch
    }
    return tag_branch
}

// Tell this environment's in-region git mirrors to pull the tag just pushed.
// Boots check out the tag, and the mirrors otherwise pull on their own interval,
// so without this a release's first boots reach a replica that does not have the
// tag yet and clone from github instead, which defeats the point of a local
// mirror. Only called when this job actually created a tag; releasing an
// existing branch or tag needs no trigger. JIT-16092
def TriggerMirrorSync(tag) {
    if (!env.ENVIRONMENT) {
        echo "No ENVIRONMENT set, not triggering a git mirror sync for ${tag}"
        return
    }
    // sites/ and clouds/ only reach the workspace through the customization
    // overlay SetupRepos copies into infra-provisioning, and the script needs
    // both, so run it there rather than at the workspace root.
    dir('infra-provisioning') {
        // never fatal to a release: the mirrors still pull on their own interval
        // and the boot path falls back to github for anything not mirrored yet
        def status = sh(
            returnStatus: true,
            script: """#!/bin/bash
export ENVIRONMENT="${env.ENVIRONMENT}"
scripts/trigger-nomad-gitea-mirror-sync.sh '${tag}'"""
        )
        if (status != 0) {
            echo "Could not trigger a git mirror sync for ${tag} in ${env.ENVIRONMENT}; boots fall back to github until the mirrors pull on their own"
        }
    }
}

// apply specific release tag to branch
def ApplyReleaseTagRelease(type,release) {
    git_branch = "${type}-${release}"
    sh 'git tag ' + git_branch
    sh 'git push origin '+git_branch
    return git_branch
}

def ReconfigureEnvironment(hcv_environment, video_infra_branch) {
    def result = build job: 'reconfigure-autoscaler-environment',wait: true,parameters: [
        [$class: 'StringParameterValue', name: 'ENVIRONMENT', value: hcv_environment],
        [$class: 'StringParameterValue', name: 'VIDEO_INFRA_BRANCH', value: video_infra_branch]
    ]
    return result
}

def ReconfigureHAProxy(environment, video_infra_branch) {
    def result = build job: 'reconfigure-haproxy',parameters: [
        [$class: 'StringParameterValue', name: 'ENVIRONMENT', value: environment],
        [$class: 'StringParameterValue', name: 'VIDEO_INFRA_BRANCH', value: video_infra_branch]
    ]
    return result
}

def SetupSSH() {
    withCredentials([
        sshUserPrivateKey(credentialsId: 'ssh-ubuntu', keyFileVariable: 'USER_PRIVATE_KEY_PATH', usernameVariable: 'SSH_USERNAME')
    ]) {
        sh '''#!/bin/bash
        export USER_PUBLIC_KEY_PATH=~/.ssh/ssh_key.pub
        ssh-keygen -y -f "$USER_PRIVATE_KEY_PATH" > "$USER_PUBLIC_KEY_PATH"'''
        env.SSH_USERNAME=SSH_USERNAME
    }
    env.USER_PUBLIC_KEY_PATH='~/.ssh/ssh_key.pub'
}

def GetShardBase(hcv_environment) {
    def shard_base = GetEnvironmentVar(hcv_environment,'SHARD_BASE')
    if (shard_base == "false") {
        return hcv_environment
    } else {
        return shard_base
    }
    return hcv_environment
}

def GetEnvironmentVar(hcv_environment,var_name) {
    def ret = 'false';

    def environmentVal = sh(
       returnStdout: true,
       script: """#!/bin/bash
. ./sites/${hcv_environment}/stack-env.sh
echo \$${var_name}"""
    ).trim();

    if (environmentVal.length() > 0) {
        ret = environmentVal;
    }

    return ret;
}

def GetAnsibleVar(hcv_environment,var_name) {
    def ret = 'false';

    def ansibleVal = sh(
       returnStdout: true,
       script: """#!/bin/bash
CHECK_VAR="\$(yq '.${var_name}' < ./sites/${hcv_environment}/vars.yml)"
echo \$CHECK_VAR"""
    ).trim();

    if (ansibleVal.length() > 0) {
        ret = ansibleVal;
    }

    return ret;
}

// get the shape of the jigasi image via JIGASI_SHAPE variable
def JigasiShapeFromEnvironment(environment) {
    dir('infra-provisioning') {
        def shape = sh(
        returnStdout: true,
        script: """#!/bin/bash
. ./clouds/oracle.sh
. ./sites/${environment}/stack-env.sh
if [ -z "\$JIGASI_SHAPE" ]; then
    echo \$SHAPE_A_1
else
    echo \$JIGASI_SHAPE
fi
""").trim();
        return shape
    }        
}

def ImageArchFromShape(shape) {
    dir('infra-provisioning') {
        def arch = sh(
        returnStdout: true,
        script: """#!/bin/bash
. ./clouds/oracle.sh
arch_from_shape ${shape}
echo \$IMAGE_ARCH"""
        ).trim();
        return arch
    }
}

// default image architecture for an image type when IMAGE_ARCH is not set,
// matching the per-type default used by the build scripts (see scripts/image-arch.sh)
def DefaultImageArch(image_type) {
    dir('infra-provisioning') {
        def arch = sh(
        returnStdout: true,
        script: """#!/bin/bash
. ./scripts/image-arch.sh
default_arch_from_type ${image_type}
echo \$IMAGE_ARCH"""
        ).trim();
        return arch
    }
}

// get the shape of the signal image via DEFAULT_SIGNAL_SHAPE variable
def SignalShapeFromEnvironment(environment) {
    dir('infra-provisioning') {
        def shape = sh(
        returnStdout: true,
        script: """#!/bin/bash
. ./clouds/oracle.sh
. ./sites/${environment}/stack-env.sh
if [ -z "\$DEFAULT_SIGNAL_SHAPE" ]; then
    echo \$SHAPE_A_1
else
    echo \$DEFAULT_SIGNAL_SHAPE
fi
""").trim();
        return shape
    }        
}

// get the shape of the JVB image via ENABLE_A_1 variable
def JVBShapeFromEnvironment(environment) {
    dir('infra-provisioning') {
        def shape = sh(
        returnStdout: true,
        script: """#!/bin/bash
. ./clouds/oracle.sh
. ./sites/${environment}/stack-env.sh
if [ "\$ENABLE_A_2" == "true" ]; then
    echo \$SHAPE_A_2
elif [ "\$ENABLE_A_1" == "true" ]; then
    echo \$SHAPE_A_1
else
    echo \$JVB_SHAPE
fi
""").trim();
        return shape
    }        
}

def OracleRegionFromCloud(cloud) {
        def region = sh(
        returnStdout: true,
        script: """#!/bin/bash
. ./clouds/${cloud}.sh
echo \$ORACLE_REGION"""
        ).trim();
        return region

}

// Extract grid name from a full grid URL or return as-is if already a short name.
// e.g. "https://torture-test-us-phoenix-1-validocker-grid.jitsi.net" -> "validocker"
// e.g. "validate" -> "validate"
def GridNameFromUrl(grid_url) {
    def name = grid_url
    // Strip scheme if present
    name = name.replaceFirst(/^https?:\/\//, '')
    // Strip port and path
    name = name.replaceFirst(/[\/:].*$/, '')
    // Match pattern: {environment}-{region}-{grid_name}-grid.{domain}
    def matcher = (name =~ /^.+-(.+)-grid\..*$/)
    if (matcher.matches()) {
        return matcher[0][1]
    }
    // Not a URL pattern, return as-is (already a short name)
    return grid_url
}

// group: builds that take turns on the grid (e.g. behind one lock) share one reservation, see grid-scale.sh
def GridRequestSlots(grid_name, slots, timeout = 900, group = '') {
    sh """#!/bin/bash
        export GRID_NAME="${grid_name}"
        export GRID_SLOTS_REQUESTED="${slots}"
        export GRID_WAIT_TIMEOUT="${timeout}"
        export GRID_RESERVATION_GROUP="${group}"
        scripts/grid-scale.sh request
    """
}

def GridReleaseSlots(grid_name) {
    sh """#!/bin/bash
        export GRID_NAME="${grid_name}"
        scripts/grid-scale.sh release
    """
}

def LoadGovernanceHooks() {
    def rootDir = pwd()
    return load("${rootDir}/jenkins/groovy/GovernanceHooks.groovy")
}

return this