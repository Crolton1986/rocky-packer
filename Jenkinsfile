// Monthly rebuild of the Rocky Linux 10 CIS image. Needs a Linux agent with bash, curl,
// gpg, ssh-keygen, unzip and network access to Prism Central and the internet.
//
// Jenkins credentials (IDs are examples, rename to suit):
//   nutanix-pc        Username with password  -> NUTANIX_USERNAME / NUTANIX_PASSWORD
//   nutanix-endpoint  Secret text             -> NUTANIX_ENDPOINT
//   rocky-pkrvars     Secret file             -> your site.pkrvars.hcl (cluster, subnet, ...)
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
    booleanParam(name: 'SKIP_VERIFY', defaultValue: false, description: 'Skip the clone verify step')
  }
  stages {
    stage('Lint') {
      steps { sh './build.sh --lint' }
    }
    stage('Build and verify') {
      environment {
        NUTANIX = credentials('nutanix-pc')          // sets NUTANIX_USR and NUTANIX_PSW
        NUTANIX_ENDPOINT = credentials('nutanix-endpoint')
        PKR_VAR_cis_level = "${params.CIS_LEVEL}"
      }
      steps {
        withCredentials([file(credentialsId: 'rocky-pkrvars', variable: 'PKRVARS')]) {
          sh '''
            set -eu
            export NUTANIX_USERNAME="$NUTANIX_USR" NUTANIX_PASSWORD="$NUTANIX_PSW"
            args="-var-file $PKRVARS"
            [ "$SKIP_VERIFY" = true ] && args="$args --skip-verify"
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
