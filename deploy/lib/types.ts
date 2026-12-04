export interface DeployUrl {
  label: string;
  url: string;
}

export interface PackageDescriptor {
  ref: string;
  drvPath: string | null;
  storePath: string | null;
  system: string | null;
  isDerivation: boolean;
}

export interface TargetDerivationDescriptor extends PackageDescriptor {
  attr: string;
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

export interface NomadJobPayload {
  Job: {
    ID: string;
    Name: string;
    Namespace?: string;
    Region?: string;
    Datacenters?: string[];
    Type?: string;
    Meta?: Record<string, string>;
    [key: string]: unknown;
  };
}

export interface DeployJobMeta {
  app: string;
  env: string;
  envScoped: boolean;
  jobName: string;
  namespace: string;
  region: string;
  targetHost: string | null;
  targetSystem: string;
  hostSystem: string;
  urls: DeployUrl[];
  localArtifacts: Record<string, PackageDescriptor>;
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
  | "secrets-sync"
  | "help";

export interface CliOptions {
  command: Subcommand;
  positional: string[];
  namespace?: string;
  env?: string;
  job?: string;
  flake?: string;
  src?: string;
  targetHost?: string;
  targetSystem?: string;
  baseDomain?: string;
  nomadAddr?: string;
  nomadToken?: string;
  arcanumIdentity?: string;
  dryRun: boolean;
  skipSecrets: boolean;
  skipBuild: boolean;
  noWait: boolean;
  json: boolean;
  task?: string;
  stderr: boolean;
  follow: boolean;
}
