@{
    # =====================================================
    # Global analysis settings
    # =====================================================

    Severity            = @(
        'Error'
        'Warning'
        'Information'
    )

    IncludeDefaultRules = $true

    # =====================================================
    # Rule exclusions
    # =====================================================

    ExcludeRules        = @(
        # Write-Host is intentionally used for CI logging.
        'PSAvoidUsingWriteHost'
    )

    # =====================================================
    # Rule configuration
    # =====================================================

    Rules               = @{

        # -------------------------------------------------
        # Security
        # -------------------------------------------------

        PSAvoidUsingInvokeExpression                   = @{
            Enable = $true
        }

        PSAvoidUsingPlainTextForPassword               = @{
            Enable = $true
        }

        PSAvoidUsingConvertToSecureStringWithPlainText = @{
            Enable = $true
        }

        PSAvoidUsingUsernameAndPasswordParams          = @{
            Enable = $true
        }

        PSAvoidUsingComputerNameHardcoded              = @{
            Enable = $true
        }

        PSAvoidUsingAllowUnencryptedAuthentication     = @{
            Enable = $true
        }

        PSAvoidUsingBrokenHashAlgorithms               = @{
            Enable = $true
        }

        PSAvoidUsingWMICmdlet                          = @{
            Enable = $true
        }

        # -------------------------------------------------
        # PowerShell best practices
        # -------------------------------------------------

        PSUseApprovedVerbs                             = @{
            Enable = $true
        }

        PSUseDeclaredVarsMoreThanAssignments           = @{
            Enable = $true
        }

        PSAvoidUsingCmdletAliases                      = @{
            Enable = $true
        }

        PSAvoidUsingEmptyCatchBlock                    = @{
            Enable = $true
        }

        PSAvoidUsingPositionalParameters               = @{
            Enable = $true
        }

        PSAvoidGlobalVars                              = @{
            Enable = $true
        }

        PSUseShouldProcessForStateChangingFunctions    = @{
            Enable = $true
        }

        PSUseSupportsShouldProcess                     = @{
            Enable = $true
        }

        PSUseOutputTypeCorrectly                       = @{
            Enable = $true
        }

        PSUsePSCredentialType                          = @{
            Enable = $true
        }

        PSAvoidUsingDeprecatedManifestFields           = @{
            Enable = $true
        }

        # -------------------------------------------------
        # Function naming
        # -------------------------------------------------

        PSUseSingularNouns                             = @{
            Enable = $true
        }

        # -------------------------------------------------
        # Formatting
        # -------------------------------------------------

        PSPlaceOpenBrace                               = @{
            Enable             = $true
            OnSameLine         = $true
            NewLineAfter       = $true
            IgnoreOneLineBlock = $true
        }

        PSPlaceCloseBrace                              = @{
            Enable             = $true
            NewLineAfter       = $true
            IgnoreOneLineBlock = $true
            NoEmptyLineBefore  = $false
        }

        PSUseConsistentIndentation                     = @{
            Enable              = $true
            Kind                = 'space'
            IndentationSize     = 4
            PipelineIndentation = 'IncreaseIndentationForFirstPipeline'
        }

        PSUseConsistentWhitespace                      = @{
            Enable                                  = $true
            CheckInnerBrace                         = $true
            CheckOpenBrace                          = $true
            CheckOpenParen                          = $true
            CheckOperator                           = $true
            CheckPipe                               = $true
            CheckSeparator                          = $true
            # Aligned hashtable assignments are required by PSAlignAssignmentStatement.
            IgnoreAssignmentOperatorInsideHashTable = $true
        }

        PSAlignAssignmentStatement                     = @{
            Enable         = $true
            CheckHashtable = $true
        }

        PSUseCorrectCasing                             = @{
            Enable = $true
        }

        PSAvoidTrailingWhitespace                      = @{
            Enable = $true
        }

        # -------------------------------------------------
        # Maintainability
        # -------------------------------------------------

        PSUseConsistentLineEndings                     = @{
            Enable = $true
        }

        PSAvoidLongLines                               = @{
            Enable            = $true
            MaximumLineLength = 120
        }
    }
}
