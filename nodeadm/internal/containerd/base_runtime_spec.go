package containerd

import (
	_ "embed"
	"encoding/json"
	"fmt"
	"strings"

	"github.com/awslabs/amazon-eks-ami/nodeadm/internal/api"
	"github.com/awslabs/amazon-eks-ami/nodeadm/internal/util"
	"go.uber.org/zap"
)

const containerdBaseRuntimeSpecFile = "/etc/containerd/base-runtime-spec.json"

//go:embed base-runtime-spec.json
var defaultBaseRuntimeSpecData string

func writeBaseRuntimeSpec(cfg *api.NodeConfig) error {
	zap.L().Info("Writing containerd base runtime spec...", zap.String("path", containerdBaseRuntimeSpecFile))
	baseRuntimeSpecData, err := generateBaseRuntimeSpec(cfg)
	if err != nil {
		return err
	}
	return util.WriteFileWithDir(containerdBaseRuntimeSpecFile, baseRuntimeSpecData, configPerm)
}

func generateBaseRuntimeSpec(cfg *api.NodeConfig) ([]byte, error) {
	if len(cfg.Spec.Containerd.BaseRuntimeSpec) == 0 {
		return []byte(defaultBaseRuntimeSpecData), nil
	}
	var defaultBaseRuntimeSpecMap api.InlineDocument
	if err := json.Unmarshal([]byte(defaultBaseRuntimeSpecData), &defaultBaseRuntimeSpecMap); err != nil {
		return nil, fmt.Errorf("failed to unmarshal default base runtime spec: %v", err)
	}
	mergedBaseRuntimeSpecMap, err := util.Merge(defaultBaseRuntimeSpecMap, cfg.Spec.Containerd.BaseRuntimeSpec, json.Marshal, util.UnmarshalJSON)
	if err != nil {
		return nil, err
	}
	return json.MarshalIndent(mergedBaseRuntimeSpecMap, "", strings.Repeat(" ", 4))
}
