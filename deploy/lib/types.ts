export type StrMap = Record<string, string>;
export type DeployUrl = { label: string; url: string };

export interface PackageDescriptor {
  ref: string;
  drvPath: string | null;
  storePath: string | null;
  system: string | null;
  isDerivation: boolean;
  isNoarch?: boolean;
}

export type TargetDrv = PackageDescriptor & { attr: string };

export interface VariableSpec {
  path: string;
  baseFile: string | null;
  envFiles: string[];
  rawFiles: StrMap;
  bindings: Record<string, { source: string; key: string }>;
  staticItems: StrMap;
  purgeOnRemove: boolean;
}

export interface NomadJobPayload {
  Job: {
    ID: string;
    Name: string;
    Namespace?: string;
    Meta?: StrMap;
    TaskGroups?: Array<{
      Name?: string;
      Services?: Array<{ Tags?: string[] }>;
    }>;
    [k: string]: unknown;
  };
}

export interface DeployJobMeta {
  app: string;
  jobAttr?: string;
  env: string;
  jobName: string;
  namespace: string;
  targetHost: string | null;
  targetSystem: string;
  urls: DeployUrl[];
  localArtifacts: Record<string, PackageDescriptor>;
  localDerivations?: PackageDescriptor[];
  localPaths?: Array<{ storePath: string }>;
  targetDerivations: TargetDrv[];
  variables: VariableSpec[];
  job: NomadJobPayload;
}

export type Subcommand =
  | "run"
  | "ls"
  | "logs"
  | "open"
  | "rm"
  | "status"
  | "endpoints"
  | "exec"
  | "secrets-sync"
  | "help";

export interface CliOptions {
  command: Subcommand;
  positional: string[];
  execCommand: string[];
  namespace?: string;
  region?: string;
  env?: string;
  job?: string;
  flake?: string;
  src?: string;
  targetHost?: string;
  targetSystem?: string;
  baseDomain?: string;
  nomadAddr?: string;
  nomadToken?: string;
  authMethod?: string;
  arcanumIdentity?: string;
  group?: string;
  task?: string;
  dryRun: boolean;
  skipSecrets: boolean;
  skipBuild: boolean;
  noWait: boolean;
  json: boolean;
  all: boolean;
  stderr: boolean;
  follow: boolean;
}
