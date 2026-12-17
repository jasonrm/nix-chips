export interface DeployUrl {
  label: string;
  url: string;
}

export interface PackageDescriptor {
  ref: string;
  drvPath: string | null;
  storePath: string | null;
  outputs?: string[];
  system: string | null;
  isDerivation: boolean;
  isNoarch?: boolean;
}

export interface TargetDerivationDescriptor extends PackageDescriptor {
  attr: string;
}

export interface LocalPathDescriptor {
  storePath: string;
}

export interface VariableBindingSpec {
  source: string;
  key: string;
}

export interface VariableSpec {
  path: string;
  baseFile: string | null;
  envFiles: string[];
  rawFiles: Record<string, string>;
  bindings: Record<string, VariableBindingSpec>;
  staticItems: Record<string, string>;
  purgeOnRemove: boolean;
}

export interface NomadJobServiceSpec {
  Name?: string;
  PortLabel?: string;
  Tags?: string[];
}

export interface NomadTaskGroupSpec {
  Name?: string;
  Services?: NomadJobServiceSpec[];
}

export interface NomadJobPayload {
  Job: {
    ID: string;
    Name: string;
    Namespace?: string;
    Region?: string;
    Datacenters?: string[];
    Type?: string;
    Meta?: Record<string, string>;
    TaskGroups?: NomadTaskGroupSpec[];
    [key: string]: unknown;
  };
}

export interface DeployJobMeta {
  app: string;
  jobAttr?: string;
  env: string;
  envScoped: boolean;
  jobName: string;
  namespace: string;
  region: string;
  targetHost: string | null;
  targetSystem: string;
  hostSystem: string;
  rev?: string;
  urls: DeployUrl[];
  localArtifacts: Record<string, PackageDescriptor>;
  localDerivations?: PackageDescriptor[];
  localPaths?: LocalPathDescriptor[];
  targetDerivations: TargetDerivationDescriptor[];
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
  dryRun: boolean;
  skipSecrets: boolean;
  skipBuild: boolean;
  noWait: boolean;
  json: boolean;
  all: boolean;
  group?: string;
  task?: string;
  stderr: boolean;
  follow: boolean;
}
