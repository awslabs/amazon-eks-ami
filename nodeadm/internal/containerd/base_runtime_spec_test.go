package containerd

import (
	"encoding/json"
	"fmt"
	"math"
	"testing"

	"github.com/stretchr/testify/assert"
	"k8s.io/apimachinery/pkg/runtime"

	"github.com/awslabs/amazon-eks-ami/nodeadm/internal/api"
)

func TestBaseRuntimeSpecRlimits(t *testing.T) {
	newConfig := func(process string) *api.NodeConfig {
		return &api.NodeConfig{Spec: api.NodeConfigSpec{Containerd: api.ContainerdOptions{
			BaseRuntimeSpec: api.InlineDocument{"process": runtime.RawExtension{Raw: []byte(process)}},
		}}}
	}

	tests := []struct {
		name     string
		limit    string
		expected uint64
	}{
		{name: "unlimited", limit: "18446744073709551615", expected: math.MaxUint64},
		{name: "integer", limit: "1024", expected: 1024},
		{name: "decimal point", limit: "1024.0", expected: 1024},
		{name: "exponent", limit: "1e3", expected: 1000},
	}
	for _, test := range tests {
		t.Run(test.name, func(t *testing.T) {
			cfg, err := api.MergeNodeConfigs([]*api.NodeConfig{
				newConfig(fmt.Sprintf(`{"rlimits": [{"type": "RLIMIT_MEMLOCK", "soft": %[1]s, "hard": %[1]s}]}`, test.limit)),
				newConfig(`{"noNewPrivileges": true}`),
			})
			assert.NoError(t, err)
			data, err := generateBaseRuntimeSpec(cfg)
			assert.NoError(t, err)

			// containerd reads rlimits as uint64
			var spec struct {
				Process struct {
					Rlimits []struct {
						Type string
						Soft uint64
						Hard uint64
					}
				}
			}
			assert.NoError(t, json.Unmarshal(data, &spec))
			if assert.Len(t, spec.Process.Rlimits, 1) {
				assert.Equal(t, test.expected, spec.Process.Rlimits[0].Soft)
				assert.Equal(t, test.expected, spec.Process.Rlimits[0].Hard)
			}
		})
	}
}
