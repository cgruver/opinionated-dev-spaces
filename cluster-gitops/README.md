# Prerequisite - Install GitOps

```bash
cat << EOF | oc apply -f -
apiVersion: v1                      
kind: Namespace                 
metadata:
  name: openshift-gitops
---
apiVersion: operators.coreos.com/v1
kind: OperatorGroup
metadata:
  name: openshift-gitops-operator
  namespace: openshift-gitops
spec:
  upgradeStrategy: Default
---
apiVersion: operators.coreos.com/v1alpha1
kind: Subscription
metadata:
  name: openshift-gitops-operator
  namespace: openshift-gitops
spec:
  channel: latest 
  installPlanApproval: Manual
  name: openshift-gitops-operator 
  source: redhat-operators 
  sourceNamespace: openshift-marketplace 
  startingCSV: openshift-gitops-operator.v1.22.5
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata:
  name: gitops-cluster-admin
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: ClusterRole
  name: cluster-admin
subjects:
- kind: ServiceAccount
  name: openshift-gitops-argocd-application-controller
  namespace: openshift-gitops
EOF
```

## Approve the InstallPlan

```bash
oc project openshift-gitops
until [[ ! -z "${STARTING_CSV}" ]]
do
  STARTING_CSV=$(oc get subscription openshift-gitops-operator -o jsonpath='{.spec.startingCSV}')
  if [[ -z "${STARTING_CSV}" ]]
  then
    echo "Waiting for subscription..."
    sleep 5
  fi
done
echo "Waiting for InstallPlan approval..."
APPROVED="false"
until [[ ${APPROVED} == "true" ]]
do
  oc get installplan
  for INSTALL_PLAN in $(oc get installplan -o name)
  do
    for CSV in $(oc get ${INSTALL_PLAN} -o jsonpath='{.spec.clusterServiceVersionNames[*]}')
    do
      if [[ ${CSV} == ${STARTING_CSV} ]]
      then
        oc patch ${INSTALL_PLAN} --type merge --patch '{"spec":{"approved":true }}'
        echo "Operator InstallPlan Approved"
        APPROVED="true"
      fi
    done
  done
  if [[ ${APPROVED} == "false" ]]
  then
    sleep 5
  fi
done
until [[ $(oc get subscription openshift-gitops-operator -o jsonpath='{.status.installedCSV}') == ${STARTING_CSV} ]]
do
  echo "  ...CSV not ready yet"
  sleep 5
done
echo "CSV ${CSV} succeeded."
```

## Enable the GitOps console plugin

```bash
PLUGIN_INSTALLED="false"
for i in $(oc get console.operator cluster -o jsonpath='{.spec.plugins[*]}')
do
  if [[ ${i} == "gitops-plugin" ]]
  then
    PLUGIN_INSTALLED="true"
  fi
done
if [[ ${PLUGIN_INSTALLED} == "false" ]]
then
  oc patch console.operator cluster --type=json -p='[{"op": "add", "path": "/spec/plugins/-", "value": "gitops-plugin"}]'
fi
```

## Patch the GitOps instance to ignore pending install plans

```bash
cat << EOF > gitops-patch.yaml
spec:
  resourceHealthChecks:
  - group: operators.coreos.com
    kind: Subscription
    check: |
      health_status = {}
      if obj.status ~= nil then
        if obj.status.state == "AtLatestKnown" or obj.status.state == "UpgradePending" then
          health_status.status = "Healthy"
          health_status.message = obj.status.state
          return health_status
        end
        if obj.status.conditions ~= nil then
          numDegraded = 0
          numPending = 0
          msg = ""
          for i, condition in pairs(obj.status.conditions) do
            msg = msg .. i .. ": " .. condition.type .. " | " .. condition.status .. "\n"
            if condition.type == "InstallPlanPending" and condition.status == "True" then
              numPending = numPending + 1
            elseif (condition.type == "InstallPlanMissing" and condition.reason ~= "ReferencedInstallPlanNotFound") then
              numDegraded = numDegraded + 1
            elseif (condition.type == "CatalogSourcesUnhealthy" or condition.type == "InstallPlanFailed") and condition.status == "True" then
              numDegraded = numDegraded + 1
            end
          end
          if numDegraded == 0 and numPending == 0 then
            health_status.status = "Healthy"
            health_status.message = msg
            return health_status
          elseif numPending > 0 and numDegraded == 0 then
            health_status.status = "Progressing"
            health_status.message = "An install plan for a subscription is pending installation"
            return health_status
          else
            health_status.status = "Degraded"
            health_status.message = msg
            return health_status
          end
        end
      end
      health_status.status = "Progressing"
      health_status.message = "An install plan for a subscription is pending installation"
      return health_status
EOF
oc patch argocd openshift-gitops --type=merge --patch "$(cat gitops-patch.yaml)"
rm gitops-patch.yaml
```