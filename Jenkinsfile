// Monthly rebuild of the Rocky Linux 10 CIS image. Needs a Linux agent with bash, curl,
// gpg, jq, ssh-keygen, unzip and network access to Prism Central and the internet.
// After verify passes, the image is tagged <stream>-latest in Prism (README, "Image channels").
// One job per Prism Central: each job's rocky-pkrvars file names its Prism Central, and
// tagging works the same on every one.
//
// Jenkins credentials (IDs are examples, rename to suit):
//   nutanix-api-key   Secret text             -> NUTANIX_API_KEY (Prism Central service account)
//   rocky-pkrvars     Secret file             -> your site.pkrvars.hcl (Prism address, cluster, subnet, ...)
// To use a normal user instead of a service account, see the comment in the build stage.
// Setup steps: README.md, "Running from Jenkins".
pipeline {
  agent { label 'packer-linux' }
  triggers { cron('H H 1 * *') }          // once a month, spread by Jenkins hash
  options {
    timestamps()
    timeout(time: 3, unit: 'HOURS')
    disableConcurrentBuilds()
    buildDiscarder(logRotator(numToKeepStr: '12'))
  }
  parameters {
    choice(name: 'CIS_LEVEL', choices: ['1', '2'], description: 'CIS Server level')
    booleanParam(name: 'SKIP_VERIFY', defaultValue: false, description: 'Skip the clone verify step (also skips promotion)')
    booleanParam(name: 'PROMOTE', defaultValue: true, description: 'Tag the image <stream>-latest after verify passes')
  }
  stages {
    stage('Lint') {
      steps { sh './build.sh --lint' }
    }
    stage('Build and verify') {
      environment {
        NUTANIX_API_KEY  = credentials('nutanix-api-key')
        // User + password instead: replace the line above with
        //   NUTANIX = credentials('nutanix-pc')   (Username with password; sets NUTANIX_USR/_PSW)
        // and uncomment the export in the sh step below.
        // The Prism Central address comes from the var file. To keep it in Jenkins instead:
        //   NUTANIX_ENDPOINT = credentials('nutanix-endpoint')   (Secret text)
        CIS_LEVEL = "${params.CIS_LEVEL}"      // build.sh passes it as -var, so it beats the var file
      }
      steps {
        withCredentials([file(credentialsId: 'rocky-pkrvars', variable: 'PKRVARS')]) {
          sh '''
            set -eu
            # export NUTANIX_USERNAME="$NUTANIX_USR" NUTANIX_PASSWORD="$NUTANIX_PSW"
            args="-var-file $PKRVARS"
            [ "$SKIP_VERIFY" = true ] && args="$args --skip-verify"
            [ "$PROMOTE" = true ] || args="$args --no-promote"
            ./build.sh $args
          '''
        }
      }
    }
  }
  post {
    always {
      archiveArtifacts artifacts: 'output/**', excludes: 'output/.keys/**', allowEmptyArchive: true
    }
    cleanup { cleanWs() }
  }
}
