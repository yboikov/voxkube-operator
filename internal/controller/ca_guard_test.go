package controller

import (
	"context"
	"strings"
	"testing"

	appsv1 "k8s.io/api/apps/v1"
	corev1 "k8s.io/api/core/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/types"
	ctrl "sigs.k8s.io/controller-runtime"
	"sigs.k8s.io/controller-runtime/pkg/client/fake"

	openvoxv1alpha1 "github.com/yboikov/voxkube-operator/api/v1alpha1"
)

// Losing <cluster>-ca-tls while the CA volume survives must stop the reconcile: a new CA would lock out every agent.
func TestLostCASecretIsNotReplacedByANewCA(t *testing.T) {
	ctx := context.Background()
	s := newVoxKubeScheme(t)
	c := fake.NewClientBuilder().WithScheme(s).WithObjects(pkiCluster()).WithStatusSubresource(&openvoxv1alpha1.VoxCluster{}).Build()
	r := &VoxClusterReconciler{Client: c, Scheme: s, GitPoller: &mockGitPoller{sha: "x"}}
	reconcilePKICluster(t, c, r)
	backup := getSecret(t, c, "prod-ca-tls")
	serverCert := string(getSecret(t, c, "prod-server-tls").Data["tls.crt"])

	if err := c.Delete(ctx, getSecret(t, c, "prod-ca-tls")); err != nil {
		t.Fatal(err)
	}
	req := ctrl.Request{NamespacedName: types.NamespacedName{Namespace: "ovx", Name: "prod"}}
	_, err := r.Reconcile(ctx, req)
	if err == nil || !strings.Contains(err.Error(), "prod-ca-data") {
		t.Fatalf("expected an error naming the CA PVC, got %v", err)
	}
	if err := c.Get(ctx, types.NamespacedName{Namespace: "ovx", Name: "prod-ca-tls"}, &corev1.Secret{}); err == nil {
		t.Error("no new CA Secret may be created")
	}
	if string(getSecret(t, c, "prod-server-tls").Data["tls.crt"]) != serverCert {
		t.Error("the compilers must keep their certificate")
	}

	// Restoring the Secret heals the cluster with the same CA.
	backup.ResourceVersion = ""
	if err := c.Create(ctx, backup); err != nil {
		t.Fatal(err)
	}
	reconcilePKICluster(t, c, r)
	if string(getSecret(t, c, "prod-server-tls").Data["tls.crt"]) != serverCert {
		t.Error("a restored CA must not reissue the compiler certificate")
	}
}

// A CA PVC created by the user before the first install must not block it.
func TestPreCreatedCAPVCAllowsFirstInstall(t *testing.T) {
	s := newVoxKubeScheme(t)
	pvc := &corev1.PersistentVolumeClaim{ObjectMeta: metav1.ObjectMeta{Name: "prod-ca-data", Namespace: "ovx"}}
	c := fake.NewClientBuilder().WithScheme(s).WithObjects(pkiCluster(), pvc).WithStatusSubresource(&openvoxv1alpha1.VoxCluster{}).Build()
	r := &VoxClusterReconciler{Client: c, Scheme: s, GitPoller: &mockGitPoller{sha: "x"}}
	reconcilePKICluster(t, c, r)
	getSecret(t, c, "prod-ca-tls")
}

// A revocation rolls the compilers even while an unrelated part of the spec makes every reconcile fail.
func TestCRLRollsPodsWhileReconcileFails(t *testing.T) {
	ctx := context.Background()
	s := newVoxKubeScheme(t)
	c := fake.NewClientBuilder().WithScheme(s).WithObjects(pkiCluster()).WithStatusSubresource(&openvoxv1alpha1.VoxCluster{}).Build()
	r := &VoxClusterReconciler{Client: c, Scheme: s, GitPoller: &mockGitPoller{sha: "x"}}
	reconcilePKICluster(t, c, r)
	before := &appsv1.Deployment{}
	getObj(t, c, "prod-server", before)

	cl := &openvoxv1alpha1.VoxCluster{}
	getObj(t, c, "prod", cl)
	cl.Spec.Code = openvoxv1alpha1.ClusterCodeSpec{Mode: "git", Git: &openvoxv1alpha1.GitCodeSpec{
		Remote: "https://git.example.com/control.git", AuthType: "httpsToken", CredentialsSecretRef: "missing"}}
	if err := c.Update(ctx, cl); err != nil {
		t.Fatal(err)
	}
	ca := getSecret(t, c, "prod-ca-tls")
	ca.Data["crl.pem"] = append(append([]byte{}, ca.Data["crl.pem"]...), []byte("\n# revoked serial 2\n")...)
	if err := c.Update(ctx, ca); err != nil {
		t.Fatal(err)
	}
	if _, err := r.Reconcile(ctx, ctrl.Request{NamespacedName: types.NamespacedName{Namespace: "ovx", Name: "prod"}}); err == nil {
		t.Fatal("the missing Git credentials must still fail the reconcile")
	}

	after := &appsv1.Deployment{}
	getObj(t, c, "prod-server", after)
	if after.Spec.Template.Annotations[AnnotationCRLHash] == before.Spec.Template.Annotations[AnnotationCRLHash] {
		t.Error("the new CRL must roll the compilers")
	}
	after.Spec.Template.Annotations[AnnotationCRLHash] = before.Spec.Template.Annotations[AnnotationCRLHash]
	if specHash(after.Spec) != specHash(before.Spec) {
		t.Error("nothing but the CRL hash may change while the reconcile fails")
	}
}
