package system

import (
	"testing"

	"github.com/stretchr/testify/assert"
)

func TestGenerateEnvironmentConfig(t *testing.T) {
	envVars := map[string]string{
		"BACKSLASH":    `C:\dir\`,
		"EMPTY":        "",
		"PERCENT":      "50%",
		"PLAIN":        "simple value",
		"QUOTE_AROUND": `"quoted"`,
		"QUOTE_END":    `--name="node a"`,
		"QUOTE_INSIDE": `a "quoted" word`,
		"QUOTE_ONLY":   `"`,
	}

	actual, err := (&instanceEnvironmentAspect{}).generateEnvironmentConfig(envVars, serviceDropinConfigTemplate)
	assert.NoError(t, err)
	assert.Equal(t, `[Service]
Environment="BACKSLASH=C:\\dir\\"
Environment="EMPTY="
Environment="PERCENT=50%%"
Environment="PLAIN=simple value"
Environment="QUOTE_AROUND=\"quoted\""
Environment="QUOTE_END=--name=\"node a\""
Environment="QUOTE_INSIDE=a \"quoted\" word"
Environment="QUOTE_ONLY=\""
`, actual)
}
