# GRR Helm Chart

[GRR](https://github.com/google/grr) Rapid Response is an incident response framework focused on remote live forensics.

[Overview of GRR](https://grr-doc.readthedocs.io/)


> [!NOTE]
> Upgrading an existing install:
>
> - `selfManagedMysql` installs keep the existing passwords already stored in the `sec-mysql` Secret.
> - To switch to generated passwords, delete `sec-mysql`, run `helm upgrade`, then restart the MySQL, GRR and Fleetspeak deployments.
> - The bundled MySQL has no persistent volume, so restarting it recreates the database.


Before we get started make sure you clone the repo onto your machine.

```console
git clone https://github.com/google/osdfir-infrastructure.git
cd osdfir-infrastructure
export REPO=$(pwd)
```

> [!WARNING]
> The instructions in this guide focus on fresh installations.
> If you are upgrading an existing installation to `grr` 2.5.0+, be aware of two breaking changes:
>
> 1. Fleetspeak v0.1.19 introduced a new [`destination_service_name`](https://github.com/google/fleetspeak/compare/v0.1.18...v0.1.19?diff=split&w#diff-87cc45ad5b46064c72939b46f4f4b9ade2916a918bef02b37d181e9eb560c853) column in the `broadcasts` table.
>
>    - Before upgrading, apply this statement to your Fleetspeak MySQL datastore:
>    - `ALTER TABLE broadcasts ADD COLUMN IF NOT EXISTS destination_service_name VARCHAR(128) AFTER source_service_name;`
>
> 2. The [Fleetspeak Admin Service](templates/fleetspeak/fleetspeak-admin-service.yaml) is now a [Headless Service](https://kubernetes.io/docs/concepts/services-networking/service/#headless-services) (`clusterIP: None`) to improve gRPC connectivity.
>
>    - Before upgrading, delete the existing Service (adjust `<namespace>` and `<release>` to your install), then run `helm upgrade ...` so Helm recreates it as a headless Service:
>    - `kubectl -n <namespace> delete svc <release>-grr-fleetspeak-admin`


## 1. Quick Start

A convenient way to get started is to run GRR on a `minikube` cluster.

The GRR chart repacks the client templates for Darwin, Linux and Windows when it is installed.

The resulting `.pkg`, `.deb`, `.rpm`, and `.msi` installers are uploaded to GRR and are available in
the Admin UI under **Binaries → executables → installers**.

After the installation finishes you can download and run the respective installer for your client OS.

Make sure that your client machine has network connectivity to the `minikube ip` (see below) so it can reach the GRR server.

```console
minikube start
export REPO=$(pwd)
export NODE_IP=$(minikube ip)

# Install the GRR chart
# Use ApiCallRouterWithoutChecks for testing only; remove otherwise.
helm install grr \
  "$REPO/charts/osdfir-infrastructure/charts/grr" \
  --set grr.admin.apiDefaultRouter=ApiCallRouterWithoutChecks \
  --set clientBuilder.address="$NODE_IP" \
  --set-string clientBuilder.port=30443 \
  --set fleetspeak.frontend.expose="node" \
  --set fleetspeak.frontend.address="$NODE_IP"

# Wait for all pods to be in the 'running' state then port forward the GRR Admin UI.
kubectl port-forward service/grr-grr-admin 8000:8000
```

You can now point your browser to [http://localhost:8000](http://localhost:8000) to access the GRR Admin UI.

## 2. Build clients for an external Fleetspeak address

The chart repacks the GRR client templates when it is installed. The resulting
`.deb`, `.rpm`, and `.msi` installers are uploaded to GRR and are available in
the Admin UI under **Binaries → executables → installers**.

By default, the builder embeds the first Kubernetes node internal IP and
`fleetspeak.frontend.listenPort` in those installers. For a client outside the
cluster, set an address and port that the client can reach:

```console
helm upgrade --install grr \
  "$REPO/charts/osdfir-infrastructure/charts/grr" \
  --set clientBuilder.address=grr.example.com \
  --set-string clientBuilder.port=30443
```

When installing the unified OSDFIR Infrastructure chart, prefix these settings
with the subchart name:

```console
helm upgrade --install osdfir "$REPO/charts/osdfir-infrastructure" \
  --set grr.clientBuilder.address=grr.example.com \
  --set-string grr.clientBuilder.port=30443
```

The default self-signed Fleetspeak certificate includes the configured client
address. Changing the client address or port rotates that certificate, restarts
the Fleetspeak frontend, and creates a client-builder Job with a new name. This
allows `helm upgrade` to repack the installers without attempting to patch the
immutable pod template of the previous Job.

The builder retrieves the certificate from the external endpoint by default.
If that endpoint is not reachable from the cluster, or TLS terminates at a
proxy, provide the certificate that clients should trust:

```console
helm upgrade --install grr \
  "$REPO/charts/osdfir-infrastructure/charts/grr" \
  --set clientBuilder.address=grr.example.com \
  --set-string clientBuilder.port=443 \
  --set-file clientBuilder.trustedCert=./fleetspeak-frontend.crt
```

To configure the Fleetspeak frontend with an existing certificate instead of a
self-signed one, provide both the certificate and private key:

```console
helm upgrade --install grr \
  "$REPO/charts/osdfir-infrastructure/charts/grr" \
  --set fleetspeak.generateCert=false \
  --set-file fleetspeak.frontend.cert=./fleetspeak-frontend.crt \
  --set-file fleetspeak.frontend.key=./fleetspeak-frontend.key \
  --set-file clientBuilder.trustedCert=./fleetspeak-frontend.crt
```

### 2.1. Validate with KIND

Expose the default Fleetspeak NodePort when creating a disposable KIND cluster:

```yaml
# kind.yaml
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
nodes:
  - role: control-plane
    extraPortMappings:
      - containerPort: 30443
        hostPort: 30443
        protocol: TCP
```

```console
kind create cluster --name grr-client-test --config kind.yaml
```

Choose an address that is reachable both from the target client and, when
certificate discovery is used, from the cluster. Install the chart with that
address:

```console
export FLEETSPEAK_ADDRESS=<externally-reachable-address>

# Use ApiCallRouterWithoutChecks for testing only; remove otherwise.
helm upgrade --install grr \
  "$REPO/charts/osdfir-infrastructure/charts/grr" \
  --set grr.admin.apiDefaultRouter=ApiCallRouterWithoutChecks \
  --set clientBuilder.address="$FLEETSPEAK_ADDRESS" \
  --set-string clientBuilder.port=30443 \
  --wait
```

Verify TLS reachability before waiting for the client build:

```console
openssl s_client \
  -connect "$FLEETSPEAK_ADDRESS:30443" \
  -servername "$FLEETSPEAK_ADDRESS" </dev/null
```

Wait for the current builder Job and inspect its logs:

```console
kubectl wait --for=condition=complete \
  job -l app.kubernetes.io/component=client-builder \
  --timeout=20m

kubectl logs \
  job/$(kubectl get job \
    -l app.kubernetes.io/component=client-builder \
    -o jsonpath='{.items[0].metadata.name}')
```

Open the GRR Admin UI and download an installer:

```console
kubectl port-forward service/grr-grr-admin 8000:8000
```

After installing it on a test machine, confirm the new client appears in GRR
and that its Fleetspeak connection targets the configured external address and
port.

## 3. Run GRR with Fleetspeak-on-Spanner

[GRR](https://github.com/google/grr) and [Fleetspeak](https://github.com/google/fleetspeak) are both backed by a datastore for their operational data.

The default datastore implementation for both GRR and Fleetspeak is MySQL.

MySQL is a reasonable choice for GRR installations with less than 10,000 clients.

If your fleet is surpassing 10,000 GRR clients we recommend exploring the option of running Fleetspeak on [Google Cloud Spanner](https://cloud.google.com/spanner).

You can find more background information about the configuration in this [blog post](https://osdfir.blogspot.com/2025/06/unlocking-fleetspeak-large-scale-and.html).

If you would like to test the Fleetspeak-on-Spanner setup before adopting the approach you can do so with `minikube` and the [Spanner emulator](https://docs.cloud.google.com/spanner/docs/emulator).

Follow the instructions below to set up GRR with Fleetspeak-on-Spanner on `minikube`.

```console
minikube start --insecure-registry="192.168.49.0/24" --addons=registry
export REPO=$(pwd)
export NODE_IP=$(minikube ip)

# Use ApiCallRouterWithoutChecks for testing only; remove otherwise.
helm install grr \
  "$REPO/charts/osdfir-infrastructure/charts/grr" \
  --set grr.admin.apiDefaultRouter=ApiCallRouterWithoutChecks \
  --set clientBuilder.address="$NODE_IP" \
  --set-string clientBuilder.port=30443 \
  --set fleetspeak.frontend.expose="node" \
  --set fleetspeak.frontend.address="$NODE_IP"  \
  --set clientBuilder.kanikoInsecure=true \
  --set fleetspeak.spanner.emulateSpanner=true  \
  --set fleetspeak.spanner.useSpanner=true

# Wait for all pods to be in the 'running' state and the client builder job to complete
kubectl get job
# The output should look similar to the below:
# NAME                     STATUS     COMPLETIONS   DURATION   AGE
# grr-grr-client-builder   Complete   1/1           9m55s      11m
kubectl wait --for=condition=complete job --all --timeout=900s
# The output should look similar to the below:
# job.batch/grr-grr-client-builder condition met

# Port forward the GRR Admin UI
kubectl port-forward service/grr-grr-admin 8000:8000
```

You can now point your browser to [http://localhost:8000](http://localhost:8000) to access the GRR Admin UI and run some test Flows.

## 4. Run GRR on GKE with Internal Loadbalancer

Running GRR on the [Google Kubernetes Engine](https://cloud.google.com/kubernetes-engine) (GKE) requires that you configure the cluster and the auxiliary infrastructure first.

You can do that by following the instructions in this [README.md](../../../../extras/gcp/tf/README.md).

Once you executed those documented steps you can return here and apply the helm chart following the instructions below.

> [!NOTE]
> The environment variables refered to below are set by `terraform` at [the end of the infrastructure provisioning process](../../../../extras/gcp/tf/README.md#22-capture-environment-variables-for-later-use).

```console
export REPO=$(pwd)

# Use ApiCallRouterWithoutChecks for testing only; remove otherwise.
helm install grr \
  "$REPO/charts/osdfir-infrastructure/charts/grr" \
  --set global.projectId="$PROJECT_ID" \
  --set global.selfManagedMysql=false \
  --set global.gcpSecretManager.enabled=true \
  --set grr.namespace="grr" \
  --set grr.admin.apiDefaultRouter=ApiCallRouterWithoutChecks \
  --set grr.mysqlDb.address="$MYSQL_DB_ADDRESS" \
  --set clientBuilder.address="$FLEETSPEAK_FRONTEND" \
  --set-string clientBuilder.port=30443 \
  --set fleetspeak.mysqlDb.address="$MYSQL_DB_ADDRESS" \
  --set fleetspeak.frontend.expose="internal" \
  --set fleetspeak.frontend.address="$FLEETSPEAK_FRONTEND"  \
  --set clientBuilder.kanikoInsecure=true

# Wait for all pods to be in the 'running' state and the client builder job to complete
kubectl get job -n grr
# The output should look similar to the below:
# NAME                     STATUS     COMPLETIONS   DURATION   AGE
# grr-grr-client-builder   Complete   1/1           9m55s      11m
kubectl wait --for=condition=complete job --all --timeout=900s -n grr
# The output should look similar to the below:
# job.batch/grr-grr-client-builder condition met

# Port forward the GRR Admin UI
kubectl port-forward service/grr-grr-admin 8000:8000 -n grr
```

## License

Copyright &copy; 2026 OSDFIR Infrastructure

Licensed under the Apache License, Version 2.0 (the "License");
you may not use this file except in compliance with the License.
You may obtain a copy of the License at

<http://www.apache.org/licenses/LICENSE-2.0>

Unless required by applicable law or agreed to in writing, software
distributed under the License is distributed on an "AS IS" BASIS,
WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
See the License for the specific language governing permissions and
limitations under the License.
