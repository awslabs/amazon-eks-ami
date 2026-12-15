package system

import (
	"bytes"
	"context"
	_ "embed"
	"encoding/json"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"time"

	"go.uber.org/zap"

	"github.com/awslabs/amazon-eks-ami/nodeadm/internal/aws/imds"
	"github.com/awslabs/amazon-eks-ami/nodeadm/internal/networkmanager"
	"github.com/awslabs/amazon-eks-ami/nodeadm/internal/util"
)

type NetworkctlInterface struct {
	Name                string `json:"Name"`
	Driver              string `json:"Driver"`
	AdministrativeState string `json:"AdministrativeState"`
}

type NetworkctlList struct {
	Interfaces []NetworkctlInterface `json:"Interfaces"`
}

const (
	networkDeviceDir   = "/sys/class/net"
	macAddressFileName = "address"
)

// the drivers that 90-eks.rules hands to udev-net-manager.
var udevNetManagerDrivers = map[string]bool{
	"vif":     true,
	"ena":     true,
	"ixgbevf": true,
}

// EnsureEKSNetworkConfiguration will assert and wait for the OS networking
// stack components required for EKS to be configured and ready.
func EnsureEKSNetworkConfiguration(ctx context.Context, interfaceManagerCache util.FSCache) error {
	primaryENIMac, err := imds.DefaultClient().GetProperty(ctx, imds.MAC)
	if err != nil {
		return fmt.Errorf("failed to get MAC from IMDS: %w", err)
	}
	primaryLinkName, err := getLinkNameByMacAddress(primaryENIMac)
	if err != nil {
		return fmt.Errorf("failed to determine the name of primary link: %w", err)
	}
	if err := ensureInterfacesConfigured(ctx, primaryLinkName, interfaceManagerCache); err != nil {
		return fmt.Errorf("failed to ensure primary ENI only configuration: %w", err)
	}
	return nil
}

func collectExpectedManagedInterfaceNames(interfaceManagerCache util.FSCache) ([]string, error) {
	return networkmanager.ManagedInterfaces(interfaceManagerCache, networkmanager.InterfaceMAC)
}

func getLinkNameByMacAddress(macAddress string) (string, error) {
	entries, err := os.ReadDir(networkDeviceDir)
	if err != nil {
		return "", err
	}
	for _, entry := range entries {
		linkName := entry.Name()
		interfaceDir := filepath.Join(networkDeviceDir, linkName)
		currentAddressesFile := filepath.Join(interfaceDir, macAddressFileName)
		// #nosec G304 // variable read from target directory
		currentAddressBytes, err := os.ReadFile(currentAddressesFile)
		if err != nil {
			zap.L().Info("skipping interface because of an error reading address file", zap.String("linkName", linkName), zap.Error(err))
			continue
		}
		currentAddress := strings.TrimSpace(string(currentAddressBytes))
		if currentAddress != macAddress {
			continue
		}
		return linkName, nil
	}
	return "", fmt.Errorf("could not find interface with MAC address %q", macAddress)
}

func ensureInterfacesConfigured(ctx context.Context, primaryLinkName string, interfaceManagerCache util.FSCache) error {
	ctx, cancel := context.WithTimeout(ctx, 1*time.Minute)
	defer cancel()
	for {
		select {
		case <-ctx.Done():
			return ctx.Err()
		case <-time.After(50 * time.Millisecond):
			zap.L().Info("checking link states...")
			requiredManagedInterfaceNames, err := collectExpectedManagedInterfaceNames(interfaceManagerCache)
			if err != nil {
				return err
			}
			requiredManagedMap := map[string]bool{
				// the primary interface should always be managed
				primaryLinkName: false,
			}
			for _, interfaceName := range requiredManagedInterfaceNames {
				requiredManagedMap[interfaceName] = false
			}

			var rawListOutput bytes.Buffer
			var networkctlOutput NetworkctlList
			cmd := exec.CommandContext(ctx, "networkctl", "list", "--json=pretty")
			cmd.Stdout = &rawListOutput
			cmd.Stderr = os.Stderr
			if err := cmd.Run(); err != nil {
				return err
			}
			if err := json.Unmarshal(rawListOutput.Bytes(), &networkctlOutput); err != nil {
				return err
			}

			// circuit break to false if we find an interface that is NOT
			// unmanaged but SHOULD be.
			requiredUnmanaged := true

			for _, link := range networkctlOutput.Interfaces {
				if _, required := requiredManagedMap[link.Name]; required {
					if link.AdministrativeState == "configured" {
						zap.L().Info("link configured", zap.String("linkName", link.Name))
						requiredManagedMap[link.Name] = true
					} else {
						zap.L().Info("link not yet configured", zap.String("linkName", link.Name), zap.String("linkState", link.AdministrativeState))
					}
				} else {
					// ignore links that udev-net-manager does not manage, such as
					// mlx5_core. links with no reported driver are still checked.
					if link.Driver != "" && !udevNetManagerDrivers[link.Driver] {
						zap.L().Info("ignoring link not managed by udev-net-manager", zap.String("linkName", link.Name), zap.String("driver", link.Driver))
						continue
					}
					if link.AdministrativeState != "unmanaged" {
						requiredUnmanaged = false
						zap.L().Info("secondary link not yet unmanaged", zap.String("linkName", link.Name), zap.String("linkState", link.AdministrativeState))
					} else {
						zap.L().Info("secondary link unmanaged", zap.String("linkName", link.Name))
					}
				}
			}

			// circuit break to false if we find an interface that is NOT
			// managed but SHOULD be.
			requiredManaged := true
			for _, managed := range requiredManagedMap {
				requiredManaged = requiredManaged && managed
			}
			if requiredManaged && requiredUnmanaged {
				return nil
			}
		}
	}
}
